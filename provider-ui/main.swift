import AppKit
import Darwin
import Foundation
import UserNotifications

private let stripID = NSTouchBarItem.Identifier("local.agents.usagetouchbar.strip")
private enum Runtime {
    // Test mode only: the absolute folder that holds verification artifacts, from USAGE_TEST_ROOT.
    static let work = ProcessInfo.processInfo.environment["USAGE_TEST_ROOT"] ?? ""
    static func guarded(_ path: String) -> String {
        guard work.hasPrefix("/") else { fatalError("USAGE_TEST_ROOT must be an absolute path") }
        let root = URL(fileURLWithPath: work).resolvingSymlinksInPath().standardizedFileURL.path
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard path.hasPrefix("/"), url.path.hasPrefix(root + "/") else { fatalError("Verification paths must be inside execution artifacts") }
        return url.path
    }
    #if PROVIDER_TEST
    static let script = guarded(ProcessInfo.processInfo.environment["USAGE_TEST_READER"] ?? "")
    static let config = guarded(ProcessInfo.processInfo.environment["USAGE_TEST_CONFIG"] ?? "")
    static let state = guarded(ProcessInfo.processInfo.environment["USAGE_TEST_STATE"] ?? "")
    static let cache: String = {
        let data = try! Data(contentsOf: URL(fileURLWithPath: config))
        let row = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        return guarded(row["cache_dir"] as! String)
    }()
    #else
    // The reader ships inside the app (build-provider.sh copies it into Resources); its cache lives in Application Support.
    static let script: String = {
        guard let path = Bundle.main.path(forResource: "statusline", ofType: "sh") else { fatalError("Bundled usage reader missing") }
        return path
    }()
    static let state = NSHomeDirectory() + "/Library/Application Support/UsageTouchBar"
    static let cache = state + "/cache"
    #endif
    static let desktopHistory: URL? = {
        #if PROVIDER_TEST
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: config)),
              let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = row["claude_desktop_history"] as? String else { return nil }
        return URL(fileURLWithPath: guarded(path))
        #else
        return URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Claude/plan-usage-history.json")
        #endif
    }()
    static let ledger = URL(fileURLWithPath: state + "/notifications.json")
    static var events: URL {
        #if PROVIDER_TEST
        return URL(fileURLWithPath: state + "/events.jsonl")
        #else
        return URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/UsageTouchBar/events.jsonl")
        #endif
    }
    // About 1 MB per file, plus one older file.
    static var eventLogLimit: UInt64 {
        #if PROVIDER_TEST
        if let raw = ProcessInfo.processInfo.environment["USAGE_TEST_LOG_MAX_BYTES"], let limit = UInt64(raw), limit > 0 { return limit }
        #endif
        return 1 << 20
    }
}

/// The app log: one JSON object per line, appended off the main thread and rotated by size.
private final class EventLog: @unchecked Sendable {
    private let url: URL
    private let limit: UInt64
    private let queue = DispatchQueue(label: "local.agents.usagetouchbar.events", qos: .utility)

    init(url: URL, limit: UInt64) {
        self.url = url
        self.limit = limit
    }

    func append(_ row: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: row) else { return }
        line.append(0x0A)
        queue.async { [url, limit] in
            let files = FileManager.default
            if !files.fileExists(atPath: url.path) {
                try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                files.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.write(contentsOf: line)
            try? handle.close()
            guard size + UInt64(line.count) > limit else { return }
            let older = url.appendingPathExtension("1")
            try? files.removeItem(at: older)
            try? files.moveItem(at: url, to: older)
        }
    }

    /// Waits for every queued row, so a row written just before exit is not lost.
    func flush() { queue.sync {} }
}
private let scriptPath = Runtime.script
// Re-presenting the system modal bar dismisses native HUD popups (brightness, volume, sliders),
// so only reclaim the overlay after it has stayed covered for this long.
private let reclaimGraceSeconds: TimeInterval = 10
private let usageProviders = ["claude", "codex", "grok"]
private let harnessNames = Set(usageProviders)

private func slotKey(_ provider: String) -> String {
    provider == "claude" ? "week" : provider
}

private func loadDFR() -> Bool {
    let path = "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation"
    return dlopen(path, RTLD_NOW) != nil
}

private func dfrSetPresence(_ identifier: NSTouchBarItem.Identifier, _ on: Bool) {
    typealias Fn = @convention(c) (CFString, Bool) -> Void
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "DFRElementSetControlStripPresenceForIdentifier")
            ?? {
                let handle = dlopen(
                    "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
                    RTLD_NOW
                )
                return handle.flatMap { dlsym($0, "DFRElementSetControlStripPresenceForIdentifier") }
            }()
    else { return }
    let fn = unsafeBitCast(sym, to: Fn.self)
    fn(identifier.rawValue as CFString, on)
}

private func dfrCloseBox(_ on: Bool) {
    typealias Fn = @convention(c) (Bool) -> Void
    guard let handle = dlopen(
        "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
        RTLD_NOW
    ), let sym = dlsym(handle, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
    unsafeBitCast(sym, to: Fn.self)(on)
}

private func addSystemTrayItem(_ item: NSTouchBarItem) {
    let sel = NSSelectorFromString("addSystemTrayItem:")
    guard NSTouchBarItem.responds(to: sel) else { return }
    NSTouchBarItem.perform(sel, with: item)
}

private func presentBar(_ bar: NSTouchBar, strip: NSTouchBarItem.Identifier) {
    let sel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
    guard NSTouchBar.responds(to: sel) else { return }
    NSTouchBar.perform(sel, with: bar, with: strip.rawValue)
}

private func dismissBar(_ bar: NSTouchBar) {
    let sel = NSSelectorFromString("dismissSystemModalTouchBar:")
    guard NSTouchBar.responds(to: sel) else { return }
    NSTouchBar.perform(sel, with: bar)
}

private func parseColor(_ raw: String?) -> NSColor {
    let parts = (raw ?? "")
        .split(separator: ",")
        .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count >= 3 else {
        return NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1)
    }
    let alpha = parts.count > 3 ? parts[3] / 255.0 : 1
    return NSColor(srgbRed: parts[0] / 255.0, green: parts[1] / 255.0, blue: parts[2] / 255.0, alpha: alpha)
}

private struct Meter {
    var pct: Double?
    var end: String
    var resetsAt: TimeInterval?
    var color: NSColor
    var fetchedAt: Date? = nil
    var observedAt: Date? = nil
    var freshnessBasis = "unknown"
    var isFresh = false
    var warningAccount: String?
    var unavailableReason: String?
    var expired = false

    func fresh(at now: TimeInterval, interval: TimeInterval) -> Bool {
        guard isFresh, let date = fetchedAt, !expired else { return false }
        let age = now - date.timeIntervalSince1970
        return age >= 0 && age <= interval + 5 && (resetsAt.map { $0 > now } ?? true)
    }
}

/// Grok's per-product share of the weekly allowance, from the reader's `grok.products` card.
private struct ProductUsage {
    var rows: [(name: String, percent: Double)]
    var botPercent: Double
    var fetchedAt: Date?
    var isFresh: Bool
}

private struct Provider {
    var name: String
    var five: Meter
    var week: Meter
    var fetchedAt: Date? = nil
    var error: String? = nil
    var retryAt: Date? = nil
    var source: String? = nil
    var fetchError: String? = nil
    var readingSource: String? = nil
    var pollInterval: TimeInterval = 60
    var nextRefreshAt: Date? = nil
    var recoveryState = "normal"
    var recoverySuccesses = 0
    var requestInterval: TimeInterval = 60
    var currentFailure: String? = nil
    var requestReason: String? = nil
    var requestAttempted = false
    var deferredBy: String? = nil
    var deferredUntil: Date? = nil
    var lastAttemptAt: Date? = nil
    var attemptStartedAt: Date? = nil
    var serverRetryAt: Date? = nil
    var lastHTTPStatus: Int?
    var readAt: TimeInterval?
    var signInChanged = false
    var signInConfigured = true
    var products: ProductUsage? = nil
    var loading = false

    var weeklyOnly: Bool { name == "Grok" }
    var windows: [(String, Meter)] { weeklyOnly ? [("weekly", week)] : [("5-hour", five), ("weekly", week)] }
}

private func emptyProviderLabel(_ provider: Provider) -> String? {
    guard provider.five.pct == nil, provider.week.pct == nil else { return nil }
    return provider.loading ? "Loading" : "↻"
}

private func windowAgeLabel(_ meter: Meter, interval: TimeInterval, now: TimeInterval) -> String? {
    guard meter.pct != nil,
          !meter.fresh(at: now, interval: interval) || (meter.freshnessBasis == "desktop_acquisition" && meter.resetsAt == nil)
    else { return nil }
    guard let date = meter.fetchedAt?.timeIntervalSince1970, date <= now else { return "↻" }
    let minutes = Int((now - date) / 60)
    if minutes == 0 { return "↻\u{202F}<1m" }
    return minutes >= 60 ? "↻\u{202F}\(minutes / 60)h" : "↻\u{202F}\(minutes)m"
}

private func healthDescription(_ provider: Provider, now: TimeInterval) -> String {
    if provider.loading && emptyProviderLabel(provider) != nil { return "\(provider.name): loading usage" }
    let currentFailure = provider.currentFailure ?? provider.fetchError ?? provider.error
    let state: String
    switch currentFailure {
    case "sign_in_required":
        // Only Grok reports whether a sign-in is configured; an expired one keeps its last reading.
        state = provider.weeklyOnly && provider.signInConfigured && provider.week.pct != nil
            && (provider.week.resetsAt.map { $0 > now } ?? false)
            ? "sign-in expired; showing the last reading" : "usage reader credential unavailable"
    case "sign_in_expired":
        state = provider.lastHTTPStatus == 401 ? "usage endpoint rejected the reader credential" : "usage reader credential expired"
    case "access_denied": state = "usage access denied"
    case "account_mismatch": state = "reader credential does not match the active usage account"
    case "rate_limited": state = "usage endpoint throttled"
    case "transport_timeout", "renewal_transport_timeout": state = "usage request timed out"
    case "malformed_response", "renewal_malformed_response", "partial_response": state = "usage response incomplete or invalid"
    case "operation_timeout", "budget_timeout", "app_timeout": state = "usage read timed out"
    case "network_error": state = "connection failed"
    case "usage_unavailable": state = "usage unavailable"
    default:
        state = provider.windows.allSatisfy { $0.1.fresh(at: now, interval: provider.pollInterval) }
            ? "up to date" : "waiting for fresh usage"
    }
    var details = [state]
    for (label, meter) in provider.windows {
        var window = label
        if let date = meter.fetchedAt?.timeIntervalSince1970, date <= now {
            window += " \(Int(now - date))s old"
        } else {
            window += " age unknown"
        }
        if meter.expired || (meter.resetsAt.map { $0 <= now } ?? false) { window += " (reset elapsed)" }
        else if let reason = meter.unavailableReason {
            switch reason {
            case "missing_window": window += " (missing from response)"
            case "invalid_percent": window += " (invalid percentage)"
            case "invalid_or_ended_reset": window += " (invalid or elapsed reset)"
            case "invalid_percent_or_reset": window += " (invalid percentage or reset)"
            default: break
            }
        } else if meter.freshnessBasis == "desktop_acquisition" && meter.resetsAt == nil {
            window += " (Desktop reset unknown)"
        }
        details.append(window)
    }
    if provider.weeklyOnly, let reset = provider.week.resetsAt, reset > now {
        let time = Date(timeIntervalSince1970: reset).formatted(.dateTime.weekday(.abbreviated)
            .month(.abbreviated).day().hour().minute().second())
        details.append("resets " + time)
    }
    let next = [provider.retryAt, provider.nextRefreshAt].compactMap { $0 }.max()?.timeIntervalSince1970
    if let server = provider.serverRetryAt?.timeIntervalSince1970, server > now {
        details.append("server asked to wait \(waitText(server - now))")
    }
    if let next, next > now {
        let local = currentFailure != nil && (provider.serverRetryAt?.timeIntervalSince1970 ?? 0) < next
        details.append("\(local ? "local retry" : "next attempt") in \(waitText(next - now))")
    }
    if provider.recoveryState == "recovering" {
        details.append("stabilizing after throttling (requests every \(waitText(provider.requestInterval)), \(provider.recoverySuccesses) complete readings)")
    }
    return "\(provider.name): \(details.joined(separator: " · "))\(deferredClause(provider, now: now))"
}

private func waitText(_ seconds: TimeInterval) -> String {
    let value = max(0, Int(seconds.rounded(.up)))
    return value < 60 ? "\(value)s" : (countdown(to: Double(value), now: 0) ?? "\(value)s")
}

// Reports why the latest manual Refresh did not make a request, until that gate passes.
private func deferredClause(_ provider: Provider, now: TimeInterval) -> String {
    guard provider.requestReason == "manual" else { return "" }
    // Another reader process held the fetch; its result replaces this row when it lands.
    if provider.deferredBy == "fetch_in_progress" { return " · manual refresh joined a reading already in progress" }
    guard let until = provider.deferredUntil?.timeIntervalSince1970, until > now else { return "" }
    switch provider.deferredBy {
    case "server_retry": return " · manual refresh deferred: server asked to wait \(waitText(until - now))"
    case "manual_floor": return " · manual refresh deferred: next allowed in \(waitText(until - now))"
    default: return ""
    }
}

private func emptyMeter() -> Meter {
    Meter(pct: nil, end: "", resetsAt: nil, color: NSColor(srgbRed: 0.60, green: 0.60, blue: 0.60, alpha: 1))
}

private func snapshotDate(_ raw: Any?) -> Date? {
    guard let value = raw as? Double, value.isFinite, value > 0 else { return nil }
    return Date(timeIntervalSince1970: value)
}

private let touchStripWidth: CGFloat = 900
private let stripHeight: CGFloat = 30
private let weekSeconds: TimeInterval = 7 * 86400
private let limitRed = NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1)
private let staleAmber = NSColor(srgbRed: 1.0, green: 0.80, blue: 0.0, alpha: 1)
private let dimWhite = NSColor.white.withAlphaComponent(0.62)
private let faintWhite = NSColor.white.withAlphaComponent(0.42)
private let freshRing = NSColor(srgbRed: 0.36, green: 0.79, blue: 0.65, alpha: 1)
private let staleRing = NSColor(srgbRed: 0.94, green: 0.62, blue: 0.15, alpha: 1)
private let grokBotBlue = NSColor(srgbRed: 120.0 / 255, green: 190.0 / 255, blue: 1, alpha: 1)
private let tileKeys = ["claude", "codex", "grok"]
private let tileGap: CGFloat = 6
private let segmentsWidth: CGFloat = 5 * 3 + 4 * 2

private func markColor(_ name: String) -> NSColor {
    switch name.lowercased() {
    case "claude": return NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
    case "grok": return NSColor(srgbRed: 0.07, green: 0.55, blue: 1, alpha: 1)
    default: return NSColor(white: 0.91, alpha: 1)
    }
}

private func countdown(to stamp: TimeInterval?, now: TimeInterval) -> String? {
    guard let stamp else { return nil }
    let seconds = max(0, Int(stamp - now))
    let hours = seconds / 3600
    let minutes = seconds % 3600 / 60
    return hours > 0 ? String(format: "%dh %02dm", hours, minutes) : "\(minutes)m"
}

private func lowercaseMeridiem(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.dateFormat = format
    formatter.amSymbol = "am"
    formatter.pmSymbol = "pm"
    return formatter
}

private let weekdayFormatter = lowercaseMeridiem("EEE h:mma")
private let clockFormatter = lowercaseMeridiem("h:mma")
private let resetDateFormatter = lowercaseMeridiem("EEE MMM d, h:mma")

private func stripGlyph(_ top: Meter, _ bottom: Meter) -> NSImage {
    NSImage(size: NSSize(width: 24, height: 14), flipped: false) { _ in
        for (meter, y) in [(top, CGFloat(8.5)), (bottom, CGFloat(1.5))] {
            let track = NSRect(x: 0, y: y, width: 24, height: 4)
            NSColor.white.withAlphaComponent(0.25).setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            guard let pct = meter.pct, pct > 0 else { continue }
            var fill = track
            fill.size.width = max(4, min(24, 24 * CGFloat(pct) / 100))
            meter.color.setFill()
            NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
        }
        return true
    }
}

private struct StripFonts {
    var name: NSFont
    var label: NSFont
    var number: NSFont
    var time: NSFont
    var limit: NSFont
}

private func stripFonts() -> StripFonts {
    StripFonts(
        name: NSFont.systemFont(ofSize: 12, weight: .semibold),
        label: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
        number: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold),
        time: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
        limit: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    )
}

private func textWidth(_ text: String, _ font: NSFont, kern: CGFloat = 0) -> CGFloat {
    ceil((text as NSString).size(withAttributes: [.font: font, .kern: kern]).width)
}

private func percentText(_ meter: Meter) -> String {
    meter.pct.map { String(format: "%.0f%%", $0.rounded()) } ?? "—"
}

private func exactPercent(_ pct: Double?) -> String {
    guard let pct else { return "—" }
    let value = String(pct)
    return (value.hasSuffix(".0") ? String(value.dropLast(2)) : value) + "%"
}

/// The pace mark: how much of the week has passed.
private func elapsedFraction(_ meter: Meter, now: TimeInterval) -> Double? {
    guard let stamp = meter.resetsAt else { return nil }
    return min(1, max(0, 1 - (stamp - now) / weekSeconds))
}

/// The weekly reset as a weekday and time; an `end` from the reader wins.
private func weeklyResetText(_ meter: Meter) -> String {
    if !meter.end.isEmpty { return meter.end }
    guard let stamp = meter.resetsAt else { return "" }
    return weekdayFormatter.string(from: Date(timeIntervalSince1970: stamp))
}

/// Minutes since a reading, in the strip's age style (`↻ 25m`).
private func ageText(since date: Date?, now: TimeInterval) -> String {
    guard let stamp = date?.timeIntervalSince1970, stamp <= now else { return "↻" }
    let minutes = Int((now - stamp) / 60)
    if minutes == 0 { return "↻\u{202F}<1m" }
    return minutes >= 60 ? "↻\u{202F}\(minutes / 60)h" : "↻\u{202F}\(minutes)m"
}

/// Grok takes a fifth of the width left after the two gaps (122 pt of 621); Claude and Codex share
/// the rest (243.5 pt each). Widths never depend on text, so a bar never rescales as its text changes.
private func tileRects(_ content: NSRect) -> [String: NSRect] {
    let available = content.width - 2 * tileGap
    let narrow = (available / 5).rounded()
    let wide = (available - narrow) / 2
    return [
        "claude": NSRect(x: content.minX, y: content.minY, width: wide, height: stripHeight),
        "codex": NSRect(x: content.minX + wide + tileGap, y: content.minY, width: wide, height: stripHeight),
        "grok": NSRect(x: content.minX + 2 * (wide + tileGap), y: content.minY, width: narrow, height: stripHeight),
    ]
}

/// One run of text (or the five-hour segments) inside a tile or page. `gap` is space after it;
/// a separator is a 14-point hairline gap.
private struct TilePart {
    enum Style: String { case segments, label, number, time, limit, separator }
    var text: String
    var style: Style
    var color: NSColor
    var tone: String
    var dim = false
    var percent: Double? = nil
    var gap: CGFloat = 0

    static func segments(_ meter: Meter, dim: Bool, gap: CGFloat = 0) -> TilePart {
        TilePart(text: "", style: .segments, color: meter.color, tone: "usage", dim: dim, percent: meter.pct ?? 0, gap: gap)
    }

    static let separator = TilePart(text: "", style: .separator, color: .white, tone: "separator")

    var kern: CGFloat { style == .label ? 0.6 : 0 }

    func font(_ fonts: StripFonts) -> NSFont {
        switch style {
        case .label: return fonts.label
        case .number: return fonts.number
        case .limit: return fonts.limit
        default: return fonts.time
        }
    }

    func width(_ fonts: StripFonts) -> CGFloat {
        switch style {
        case .segments: return segmentsWidth + gap
        case .separator: return 14
        default: return textWidth(text, font(fonts), kern: kern) + gap
        }
    }
}

private func partsWidth(_ parts: [TilePart], _ fonts: StripFonts) -> CGFloat {
    parts.reduce(0) { $0 + $1.width(fonts) }
}

/// What one tile shows, before any pixels: texts per part, fit level, fill, pace notch and flags.
private struct TileModel {
    var key: String
    var name: String
    var rect: NSRect
    var nameEnd: CGFloat
    var nameShown = true
    var empty: TilePart? = nil
    var left: [TilePart] = []
    var right: [TilePart] = []
    var level = 0
    var fill: Double? = nil
    var notch: Double? = nil
    var stale = false
    var color: NSColor
    var reset: TimeInterval? = nil

    var signature: String {
        let texts = (left + right).map { $0.style == .segments ? "seg\(Int(ceil(($0.percent ?? 0) / 20)))" : $0.text + $0.tone + ($0.dim ? "~" : "") }
        return "\(key):\(empty?.text ?? "")|\(texts.joined(separator: ","))|\(fill.map { String(format: "%.4f", $0) } ?? "-")|\(stale)|\(nameShown)"
    }
}

private func compactAge(_ age: String, level: Int) -> String {
    level >= 2 ? age.replacingOccurrences(of: "\u{202F}", with: "") : age
}

/// Left group: five-hour segments, percentage and countdown, or `Limit 1h 11m`.
private func tileLeftParts(_ provider: Provider, level: Int, now: TimeInterval) -> [TilePart] {
    guard !provider.weeklyOnly else { return [] }
    let five = provider.five
    let age = windowAgeLabel(five, interval: provider.pollInterval, now: now)
    let weekAge = windowAgeLabel(provider.week, interval: provider.pollInterval, now: now)
    if let pct = five.pct, pct >= 100, age == nil {
        let left = countdown(to: five.resetsAt, now: now) ?? five.end
        return [TilePart(text: "Limit", style: .limit, color: limitRed, tone: "limit"),
                TilePart(text: " " + left, style: .time, color: dimWhite, tone: "dim")]
    }
    var parts: [TilePart] = []
    if level < 4 {
        parts.append(.segments(five, dim: age != nil))
        parts.append(TilePart(text: " ", style: .time, color: dimWhite, tone: "dim"))
    }
    parts.append(TilePart(text: percentText(five), style: .number, color: five.pct == nil ? dimWhite : five.color,
                          tone: five.pct == nil ? "dim" : "usage", dim: age != nil))
    // Level 3: a tile whose two windows share one age shows it once, on the right.
    let shared = age != nil && age == weekAge && level >= 3
    if let age, !shared {
        parts.append(TilePart(text: " " + compactAge(age, level: level), style: .time, color: staleAmber, tone: "amber"))
    } else if age == nil, let left = countdown(to: five.resetsAt, now: now) ?? (five.end.isEmpty ? nil : five.end) {
        parts.append(TilePart(text: " " + left, style: .time, color: dimWhite, tone: "dim"))
    }
    return parts
}

/// Right group: `7D` and the weekly percentage (Grok keeps its exact decimal), or the weekly `Limit`.
private func tileRightParts(_ provider: Provider, week: Meter, level: Int, now: TimeInterval) -> [TilePart] {
    let age = windowAgeLabel(week, interval: provider.pollInterval, now: now)
    var parts: [TilePart] = []
    if level < 1 { parts.append(TilePart(text: "7D ", style: .label, color: faintWhite, tone: "faint", dim: age != nil)) }
    if let pct = week.pct {
        if pct >= 100, !provider.weeklyOnly, age == nil {
            let reset = weeklyResetText(week)
            let shown = level >= 1 ? String(reset.split(separator: " ").first ?? "") : reset
            parts.append(TilePart(text: "Limit", style: .limit, color: limitRed, tone: "limit"))
            if !shown.isEmpty { parts.append(TilePart(text: " " + shown, style: .time, color: dimWhite, tone: "dim")) }
        } else {
            parts.append(TilePart(text: provider.weeklyOnly ? exactPercent(pct) : percentText(week), style: .number,
                                  color: week.color, tone: "usage", dim: age != nil))
        }
    } else {
        parts.append(TilePart(text: "—", style: .number, color: dimWhite, tone: "dim"))
    }
    if let age { parts.append(TilePart(text: " " + compactAge(age, level: level), style: .time, color: staleAmber, tone: "amber")) }
    return parts
}

/// Builds one tile. The fit ladder applies, in order, until the left and right groups clear by
/// 8 pt: (1) drop `7D` and shorten a weekly-limit reset to its day, (2) compact ages, (3) one shared
/// stale age, (4) drop the five-hour segments. If that still overflows, the name gives way to its marker.
private func tileModel(_ key: String, _ source: Provider, rect: NSRect, now: TimeInterval, fonts: StripFonts) -> TileModel {
    let nameEnd = rect.minX + 20 + textWidth(source.name, fonts.name) + 8
    var model = TileModel(key: key, name: source.name, rect: rect, nameEnd: nameEnd, color: source.week.color)
    if let empty = emptyProviderLabel(source) {
        model.empty = TilePart(text: empty, style: .time, color: empty == "Loading" ? dimWhite : staleAmber,
                               tone: empty == "Loading" ? "dim" : "amber")
        return model
    }
    var provider = source
    // Grok after its weekly reset: `7D —` and no fill until the next reading.
    if provider.weeklyOnly, let reset = provider.week.resetsAt, reset <= now { provider.week = emptyMeter() }
    let week = provider.week
    model.color = week.color
    model.fill = week.pct.map { min(100, max(0, $0)) / 100 }
    model.notch = week.pct == nil ? nil : elapsedFraction(week, now: now)
    model.stale = windowAgeLabel(week, interval: provider.pollInterval, now: now) != nil
    model.reset = week.resetsAt
    for level in 0...4 {
        model.level = level
        model.left = tileLeftParts(provider, level: level, now: now)
        model.right = tileRightParts(provider, week: week, level: level, now: now)
        if nameEnd + partsWidth(model.left, fonts) + 8 + partsWidth(model.right, fonts) + 8 <= rect.maxX + 0.001 { return model }
    }
    model.nameShown = false
    model.nameEnd = rect.minX + 20
    return model
}

/// One provider page: everything before the weekly bar, the bar, and everything after it.
private struct PageModel {
    var key: String
    var name: String
    var lead: [TilePart] = []
    var barPercent: Double? = nil
    var barColor: NSColor = dimWhite
    var barDim = false
    var botPercent: Double? = nil
    var notch: Double? = nil
    var after: [TilePart] = []

    var texts: [String] { (lead + after).filter { $0.style != .segments && $0.style != .separator }.map(\.text) }
    var signature: String {
        "\(key):\(texts.joined(separator: ","))|\(barPercent ?? -1)|\(botPercent ?? -1)|\(barDim)"
    }
}

private let pageContentStart: CGFloat = 44

private func pageNameEnd(_ name: String, fonts: StripFonts) -> CGFloat {
    pageContentStart + textWidth(name, fonts.name) + 12
}

/// The page's bar width: what is left after the lead parts and the trailing texts.
private func pageBarWidth(_ page: PageModel, width: CGFloat, fonts: StripFonts) -> CGFloat {
    width - pageNameEnd(page.name, fonts: fonts) - partsWidth(page.lead, fonts) - 6 - partsWidth(page.after, fonts) - 10
}

private func pageModel(_ key: String, _ provider: Provider, width: CGFloat, now: TimeInterval, fonts: StripFonts) -> PageModel {
    var page = PageModel(key: key, name: provider.name)
    var week = provider.week
    if provider.weeklyOnly, let reset = week.resetsAt, reset <= now { week = emptyMeter() }
    let weekAge = windowAgeLabel(week, interval: provider.pollInterval, now: now)
    page.barPercent = week.pct
    page.barColor = week.color
    page.barDim = weekAge != nil
    page.notch = week.pct == nil ? nil : elapsedFraction(week, now: now)
    let weekText = week.pct == nil ? "—" : (provider.weeklyOnly ? exactPercent(week.pct) : percentText(week))
    let weekPart = TilePart(text: weekText, style: .number, color: week.pct == nil ? dimWhite : week.color,
                            tone: week.pct == nil ? "dim" : "usage", dim: weekAge != nil)
    let resets = week.resetsAt.map {
        TilePart(text: "resets " + resetDateFormatter.string(from: Date(timeIntervalSince1970: $0)), style: .time, color: .white, tone: "white")
    }
    if !provider.weeklyOnly {
        // Codex: both resets as clock times.
        let five = provider.five
        let fiveAge = windowAgeLabel(five, interval: provider.pollInterval, now: now)
        page.lead = [TilePart(text: "5H", style: .label, color: faintWhite, tone: "faint", gap: 6),
                     .segments(five, dim: fiveAge != nil, gap: 5),
                     TilePart(text: percentText(five), style: .number, color: five.pct == nil ? dimWhite : five.color,
                              tone: five.pct == nil ? "dim" : "usage", dim: fiveAge != nil, gap: 5)]
        if let fiveAge { page.lead.append(TilePart(text: fiveAge, style: .time, color: staleAmber, tone: "amber", gap: 4)) }
        if let reset = five.resetsAt {
            page.lead.append(TilePart(text: "resets " + clockFormatter.string(from: Date(timeIntervalSince1970: reset)),
                                      style: .time, color: dimWhite, tone: "dim", gap: 4))
            if let left = countdown(to: reset, now: now) {
                page.lead.append(TilePart(text: "(\(left))", style: .time, color: faintWhite, tone: "faint"))
            }
        }
        page.lead += [.separator, TilePart(text: "7D", style: .label, color: faintWhite, tone: "faint", gap: 6)]
        page.after = [TilePart(text: weekPart.text, style: .number, color: weekPart.color, tone: weekPart.tone, dim: weekPart.dim, gap: 6)]
        if let weekAge { page.after.append(TilePart(text: weekAge, style: .time, color: staleAmber, tone: "amber", gap: 6)) }
        if let resets { page.after.append(resets) }
        return page
    }
    // Grok: the weekly total with Grok Bot's share inside the fill and the other products after it.
    let products = week.pct == nil ? nil : provider.products
    page.after = [weekPart]
    if let weekAge, products?.isFresh != false { page.after.append(TilePart(text: " " + weekAge, style: .time, color: staleAmber, tone: "amber")) }
    page.after.append(.separator)
    var legend: [TilePart] = []
    var productAge: TilePart?
    if let products {
        page.botPercent = min(products.botPercent, week.pct ?? 0)
        let dim = !products.isFresh
        legend.append(TilePart(text: "Grok Bot " + exactPercent(products.botPercent), style: .number, color: grokBotBlue, tone: "bot", dim: dim))
        for row in products.rows where row.name != "GrokBot" && row.percent > 0 {
            let name = row.name.hasPrefix("Grok") && row.name.count > 4 ? String(row.name.dropFirst(4)) : row.name
            legend.append(TilePart(text: "  ·  \(name) \(exactPercent(row.percent))", style: .time, color: dimWhite, tone: "dim", dim: dim))
        }
        if dim { productAge = TilePart(text: " " + ageText(since: products.fetchedAt, now: now), style: .time, color: staleAmber, tone: "amber") }
    } else {
        legend.append(TilePart(text: "Bot share unavailable", style: .time, color: staleAmber, tone: "amber"))
    }
    func assemble() -> [TilePart] {
        var parts = page.after + legend
        if let productAge { parts.append(productAge) }
        if let resets { parts += [.separator, resets] }
        return parts
    }
    // Keep the bar readable: the last product rows give way first.
    let base = page
    page.after = assemble()
    while legend.count > 1, pageBarWidth(page, width: width, fonts: fonts) < 60 {
        legend.removeLast()
        page = base
        page.after = assemble()
    }
    return page
}

/// cubic-bezier(0.23, 1, 0.32, 1): the strip's ease-out, solved for x by bisection.
private func easeOut(_ t: Double) -> Double {
    let x = min(1, max(0, t))
    func bezier(_ s: Double, _ a: Double, _ b: Double) -> Double {
        3 * a * s * (1 - s) * (1 - s) + 3 * b * s * s * (1 - s) + s * s * s
    }
    var low = 0.0, high = 1.0
    for _ in 0..<24 {
        let mid = (low + high) / 2
        if bezier(mid, 0.23, 0.32) < x { low = mid } else { high = mid }
    }
    return bezier((low + high) / 2, 1, 1)
}

/// The time fraction at which `easeOut` reaches `y`, so an interrupted transition reverses from where it is.
private func easeOutInverse(_ y: Double) -> Double {
    var low = 0.0, high = 1.0
    for _ in 0..<24 {
        let mid = (low + high) / 2
        if easeOut(mid) < y { low = mid } else { high = mid }
    }
    return (low + high) / 2
}

private final class UsageStripView: NSView {
    var claude = Provider(name: "Claude", five: emptyMeter(), week: emptyMeter())
    var codex = Provider(name: "Codex", five: emptyMeter(), week: emptyMeter())
    var grok = Provider(name: "Grok", five: emptyMeter(), week: emptyMeter())

    subscript(key: String) -> Provider {
        get {
            switch key {
            case "week": return claude
            case "grok": return grok
            default: return codex
            }
        }
        set {
            switch key {
            case "week": claude = newValue
            case "grok": grok = newValue
            default: codex = newValue
            }
        }
    }
    /// A tap on a tile (`claude`, `codex` or `grok`) and its source (`touch`, `mouse`, `test`).
    var onTap: ((String, String) -> Void)?
    /// A page returned to the strip: its provider and `tap` or `timeout`.
    var onPageClose: ((String, String) -> Void)?
    private(set) var page: String?
    var reduceMotionOverride = false
    private var lastTouchAt: TimeInterval = -1
    private var pressStart: TimeInterval?
    private var rings: [String: (start: TimeInterval, stale: Bool)] = [:]
    private var transition: (key: String, start: TimeInterval, opening: Bool)?
    private var pageOpenedAt: TimeInterval = 0
    private var pageTimer: Timer?
    private var drains: [String: (start: TimeInterval, from: Double, to: Double)] = [:]
    private var drawnFill: [String: (fill: Double, reset: TimeInterval?)] = [:]
    private var animationTimer: Timer?
    private static let pressSeconds: TimeInterval = 0.12
    private static let ringHoldSeconds: TimeInterval = 0.15
    private static let ringFadeSeconds: TimeInterval = 0.25
    private static let reducedRingSeconds: TimeInterval = 0.4
    private static let pageSeconds: TimeInterval = 0.25
    private static let drainSeconds: TimeInterval = 0.3
    static let pageTimeout: TimeInterval = 6

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: touchStripWidth, height: stripHeight))
        // Touch Bar fingers arrive as direct touches, not mouse clicks; without this the strip never saw a tap.
        allowedTouchTypes = [.direct, .indirect]
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: touchStripWidth, height: stripHeight)
    }

    private var reduceMotion: Bool {
        reduceMotionOverride || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var content: NSRect {
        visibleRect.isEmpty ? bounds : bounds.intersection(visibleRect)
    }

    func show(_ slots: [String: Provider]) -> [TimeInterval] {
        for (key, row) in slots { self[key] = row }
        needsDisplay = true
        return [claude, codex, grok].flatMap { $0.windows.compactMap { $0.1.resetsAt } }
    }

    func provider(_ key: String) -> Provider { self[slotKey(key)] }

    /// What the strip and both pages show for `now`, without pixels; equal signatures look the same.
    func displaySignature(now: TimeInterval) -> String {
        let fonts = stripFonts()
        let frame = NSRect(x: 0, y: 0, width: 621, height: stripHeight)
        let rects = tileRects(frame)
        let tiles = tileKeys.map { tileModel($0, provider($0), rect: rects[$0]!, now: now, fonts: fonts).signature }
        let pages = ["codex", "grok"].map { pageModel($0, provider($0), width: frame.width, now: now, fonts: fonts).signature }
        return (tiles + pages).joined(separator: "|")
    }

    // MARK: Feedback and navigation

    func press() {
        guard !reduceMotion else { return }
        pressStart = ProcessInfo.processInfo.systemUptime
        startAnimating()
    }

    /// A provider's reading landed for a tap: green when fresh, amber when not.
    func ring(_ key: String, stale: Bool) {
        rings[key] = (ProcessInfo.processInfo.systemUptime, stale)
        startAnimating()
    }

    func openPage(_ key: String) {
        pageTimer?.invalidate()
        page = key
        let now = ProcessInfo.processInfo.systemUptime
        pageOpenedAt = now
        var start = now
        if let t = transition, !t.opening, t.key == key {
            // Reopened while closing: grow again from the size it has now.
            start = now - Self.pageSeconds * easeOutInverse(1 - easeOut((now - t.start) / Self.pageSeconds))
        }
        transition = reduceMotion ? nil : (key, start, true)
        let timer = Timer(timeInterval: Self.pageTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.closePage(reason: "timeout") }
        }
        RunLoop.main.add(timer, forMode: .common)
        pageTimer = timer
        startAnimating()
    }

    func closePage(reason: String) {
        guard let key = page else { return }
        pageTimer?.invalidate()
        pageTimer = nil
        page = nil
        let now = ProcessInfo.processInfo.systemUptime
        var start = now
        if let t = transition, t.opening, t.key == key {
            // Closed while opening: shrink back from the size it has now.
            start = now - Self.pageSeconds * easeOutInverse(1 - easeOut((now - t.start) / Self.pageSeconds))
        }
        transition = reduceMotion ? nil : (key, start, false)
        startAnimating()
        onPageClose?(key, reason)
    }

    private func startAnimating() {
        needsDisplay = true
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.animationTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func animationTick() {
        let now = ProcessInfo.processInfo.systemUptime
        if let start = pressStart, now - start > Self.pressSeconds { pressStart = nil }
        rings = rings.filter { ringAlpha($0.value.start, now: now) != nil }
        if let t = transition, now - t.start > Self.pageSeconds { transition = nil }
        drains = drains.filter { now - $0.value.start <= Self.drainSeconds }
        needsDisplay = true
        // The open page's countdown hairline moves until the page returns.
        if pressStart == nil && rings.isEmpty && transition == nil && drains.isEmpty && page == nil {
            animationTimer?.invalidate()
            animationTimer = nil
        }
    }

    /// Snaps bright on touch-down, so the touch registers at once, then eases back over 120 ms.
    private func pressAmount(now: TimeInterval) -> CGFloat {
        guard let start = pressStart else { return 0 }
        let t = (now - start) / Self.pressSeconds
        return t >= 1 ? 0 : CGFloat(1 - easeOut(t))
    }

    /// Shown, then faded over 250 ms; with Reduce Motion shown for 400 ms without fading.
    private func ringAlpha(_ start: TimeInterval, now: TimeInterval) -> CGFloat? {
        let t = now - start
        if reduceMotion { return t < Self.reducedRingSeconds ? 1 : nil }
        if t < Self.ringHoldSeconds { return 1 }
        let fade = (t - Self.ringHoldSeconds) / Self.ringFadeSeconds
        return fade >= 1 ? nil : CGFloat(1 - easeOut(fade))
    }

    // MARK: Taps

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    /// The tile under `x`; a tap in a gap goes to the nearer tile.
    func tile(at x: CGFloat) -> String {
        let rects = tileRects(content)
        return tileKeys.min { a, b in
            let ra = rects[a]!, rb = rects[b]!
            return max(ra.minX - x, x - ra.maxX, 0) < max(rb.minX - x, x - rb.maxX, 0)
        } ?? "claude"
    }

    func tap(at x: CGFloat, source: String) {
        onTap?(tile(at: x), source)
    }

    override func touchesBegan(with event: NSEvent) {
        guard let touch = event.touches(matching: .began, in: self).first(where: { $0.type == .direct }) else { return }
        lastTouchAt = ProcessInfo.processInfo.systemUptime
        tap(at: touch.location(in: self).x, source: "touch")
    }

    override func mouseDown(with event: NSEvent) {
        // A touch may also be delivered as a synthesized click; count it once.
        guard ProcessInfo.processInfo.systemUptime - lastTouchAt > 0.5 else { return }
        tap(at: convert(event.locationInWindow, from: nil).x, source: "mouse")
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let content = self.content
        guard content.width > 0 else { return }
        let fonts = stripFonts()
        let now = Date().timeIntervalSince1970
        let uptime = ProcessInfo.processInfo.systemUptime
        let rects = tileRects(content)
        let models = tileKeys.map { tileModel($0, provider($0), rect: rects[$0]!, now: now, fonts: fonts) }
        noteDrains(models, now: now, uptime: uptime)
        NSGraphicsContext.current?.saveGraphicsState()
        NSBezierPath(rect: content).addClip()
        defer { NSGraphicsContext.current?.restoreGraphicsState() }
        if let t = transition {
            let eased = easeOut((uptime - t.start) / Self.pageSeconds)
            drawExpanding(models, key: t.key, progress: CGFloat(t.opening ? eased : 1 - eased),
                          content: content, now: now, uptime: uptime, fonts: fonts)
        } else if let key = page {
            drawPage(key, content: content, now: now, uptime: uptime, fonts: fonts)
        } else {
            let press = pressAmount(now: uptime)
            for model in models { drawTile(model, press: press, uptime: uptime, fonts: fonts) }
        }
    }

    /// A weekly window that resets drains its fill to the new reading over 300 ms.
    /// Plain percentage changes never tween.
    private func noteDrains(_ models: [TileModel], now: TimeInterval, uptime: TimeInterval) {
        for model in models {
            let fill = model.empty == nil ? (model.fill ?? 0) : 0
            defer { drawnFill[model.key] = (fill, model.reset) }
            guard let previous = drawnFill[model.key], previous.fill > fill + 0.001, !reduceMotion else { continue }
            let newWindow = (model.reset ?? 0) > (previous.reset ?? .greatestFiniteMagnitude) + 60
            let ended = previous.reset.map { $0 <= now } ?? false
            guard model.empty == nil, newWindow || ended else { continue }
            drains[model.key] = (uptime, displayedFill(model.key, previous.fill, uptime: uptime), fill)
            startAnimating()
        }
    }

    private func displayedFill(_ key: String, _ fill: Double, uptime: TimeInterval) -> Double {
        guard let drain = drains[key] else { return fill }
        let t = (uptime - drain.start) / Self.drainSeconds
        return t >= 1 ? drain.to : drain.from + (drain.to - drain.from) * easeOut(t)
    }

    private func drawTile(_ model: TileModel, press: CGFloat, uptime: TimeInterval, fonts: StripFonts) {
        let rect = model.rect
        let mid = rect.midY
        let shape = NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.minY + 1, width: rect.width, height: rect.height - 2), xRadius: 6, yRadius: 6)
        NSGraphicsContext.current?.saveGraphicsState()
        shape.addClip()
        NSColor.white.withAlphaComponent(0.09 + 0.09 * press).setFill()
        rect.fill()
        if model.empty == nil {
            let fill = displayedFill(model.key, model.fill ?? 0, uptime: uptime)
            if fill > 0 {
                let width = rect.width * CGFloat(fill)
                let alpha: CGFloat = model.stale ? 0.5 : 1
                model.color.withAlphaComponent(0.30 * alpha).setFill()
                NSRect(x: rect.minX, y: rect.minY, width: width, height: rect.height).fill(using: .sourceOver)
                model.color.withAlphaComponent(0.95 * alpha).setFill()
                NSRect(x: rect.minX, y: rect.minY + 1, width: width, height: 2).fill(using: .sourceOver)
            }
            if let notch = model.notch {
                // The pace mark: a pair of notches at the top and bottom edges, time-driven, never animated.
                let x = rect.minX + rect.width * CGFloat(notch) - 1
                NSColor.white.withAlphaComponent(0.9).setFill()
                NSRect(x: x, y: rect.maxY - 6, width: 2, height: 6).fill(using: .sourceOver)
                NSRect(x: x, y: rect.minY, width: 2, height: 6).fill(using: .sourceOver)
            }
        }
        NSGraphicsContext.current?.restoreGraphicsState()
        drawRing(model.key, in: rect, uptime: uptime)

        markColor(model.name).setFill()
        NSBezierPath(roundedRect: NSRect(x: rect.minX + 8, y: mid - 4, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
        if model.nameShown {
            drawText(model.name, at: NSPoint(x: rect.minX + 20, y: baseline(fonts.name, mid: mid)), font: fonts.name, color: .white)
        }
        if let empty = model.empty {
            let width = empty.width(fonts)
            drawParts([empty], x: rect.maxX - 8 - width, mid: mid, fonts: fonts)
            return
        }
        drawParts(model.left, x: model.nameEnd, mid: mid, fonts: fonts)
        drawParts(model.right, x: rect.maxX - 8 - partsWidth(model.right, fonts), mid: mid, fonts: fonts)
    }

    private func drawRing(_ key: String, in rect: NSRect, uptime: TimeInterval) {
        guard let ring = rings[key], let alpha = ringAlpha(ring.start, now: uptime) else { return }
        (ring.stale ? staleRing : freshRing).withAlphaComponent(0.95 * alpha).setStroke()
        let path = NSBezierPath(roundedRect: NSRect(x: rect.minX + 0.75, y: rect.minY + 1.75, width: rect.width - 1.5, height: rect.height - 3.5),
                                xRadius: 5.5, yRadius: 5.5)
        path.lineWidth = 1.5
        path.stroke()
    }

    /// Opening or closing a page: the tile grows from where it sits (or shrinks back) while the others fade.
    private func drawExpanding(_ models: [TileModel], key: String, progress: CGFloat, content: NSRect,
                               now: TimeInterval, uptime: TimeInterval, fonts: StripFonts) {
        guard let start = models.first(where: { $0.key == key })?.rect else { return }
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        context?.setAlpha(1 - progress)
        context?.beginTransparencyLayer(auxiliaryInfo: nil)
        for model in models { drawTile(model, press: 0, uptime: uptime, fonts: fonts) }
        context?.endTransparencyLayer()
        context?.restoreGState()
        let rect = NSRect(x: start.minX + (content.minX - start.minX) * progress, y: content.minY,
                          width: start.width + (content.width - start.width) * progress, height: stripHeight)
        NSColor.black.setFill()
        rect.insetBy(dx: -3, dy: 0).fill()
        drawTile(tileModel(key, provider(key), rect: rect, now: now, fonts: fonts), press: 0, uptime: uptime, fonts: fonts)
    }

    private func drawPage(_ key: String, content: NSRect, now: TimeInterval, uptime: TimeInterval, fonts: StripFonts) {
        let model = pageModel(key, provider(key), width: content.width, now: now, fonts: fonts)
        let mid = content.midY
        let left = content.minX
        NSColor.white.withAlphaComponent(0.09).setFill()
        NSBezierPath(roundedRect: NSRect(x: left, y: content.minY + 1, width: content.width, height: stripHeight - 2), xRadius: 6, yRadius: 6).fill()
        // ‹ to go back, a divider, and the auto-return hairline shrinking along the top edge.
        let chevron = NSBezierPath()
        chevron.move(to: NSPoint(x: left + 14, y: mid + 5.5))
        chevron.line(to: NSPoint(x: left + 9, y: mid))
        chevron.line(to: NSPoint(x: left + 14, y: mid - 5.5))
        chevron.lineWidth = 1.8
        chevron.lineCapStyle = .round
        chevron.lineJoinStyle = .round
        NSColor.white.withAlphaComponent(0.75).setStroke()
        chevron.stroke()
        NSColor.white.withAlphaComponent(0.14).setFill()
        NSRect(x: left + 24, y: content.minY + 7, width: 1, height: 16).fill()
        let remaining = max(0, 1 - (uptime - pageOpenedAt) / Self.pageTimeout)
        NSColor.white.withAlphaComponent(0.35).setFill()
        NSRect(x: left + 6, y: content.maxY - 2, width: (content.width - 12) * CGFloat(remaining), height: 1).fill()
        markColor(model.name).setFill()
        NSBezierPath(roundedRect: NSRect(x: left + 32, y: mid - 4, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
        drawText(model.name, at: NSPoint(x: left + pageContentStart, y: baseline(fonts.name, mid: mid)), font: fonts.name, color: .white)
        var x = left + pageNameEnd(model.name, fonts: fonts)
        x = drawParts(model.lead, x: x, mid: mid, fonts: fonts)
        let barWidth = max(24, pageBarWidth(model, width: content.width, fonts: fonts))
        drawPageBar(model, in: NSRect(x: x, y: 0, width: barWidth, height: stripHeight), mid: mid)
        drawParts(model.after, x: x + barWidth + 6, mid: mid, fonts: fonts)
        drawRing(key, in: content, uptime: uptime)
    }

    private func drawPageBar(_ model: PageModel, in frame: NSRect, mid: CGFloat) {
        let height: CGFloat = model.key == "grok" ? 8 : 6
        let rect = NSRect(x: frame.minX, y: mid - height / 2, width: frame.width, height: height)
        let radius = height / 2
        NSColor.white.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        if model.barDim { context?.setAlpha(0.55) }
        if let pct = model.barPercent, pct > 0 {
            let fill = NSRect(x: rect.minX, y: rect.minY, width: min(rect.width, max(radius * 2, rect.width * CGFloat(min(100, pct)) / 100)), height: height)
            let shape = NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius)
            model.barColor.setFill()
            shape.fill()
            if let bot = model.botPercent, bot > 0 {
                // Grok Bot's share, light blue from the start of the fill, capped at the total.
                NSGraphicsContext.current?.saveGraphicsState()
                shape.addClip()
                let width = rect.width * CGFloat(min(bot, pct)) / 100
                grokBotBlue.setFill()
                NSRect(x: rect.minX, y: rect.minY, width: width, height: height).fill()
                NSColor.black.setFill()
                NSRect(x: rect.minX + width, y: rect.minY, width: 1.5, height: height).fill()
                NSGraphicsContext.current?.restoreGraphicsState()
            }
        }
        context?.restoreGState()
        guard let notch = model.notch else { return }
        let tick = NSRect(x: rect.minX + rect.width * CGFloat(notch) - 1, y: rect.minY - 3, width: 2, height: height + 6)
        NSColor.black.setFill()
        NSBezierPath(roundedRect: tick.insetBy(dx: -1, dy: -0.5), xRadius: 1.5, yRadius: 1.5).fill()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: tick, xRadius: 1, yRadius: 1).fill()
    }

    @discardableResult
    private func drawParts(_ parts: [TilePart], x start: CGFloat, mid: CGFloat, fonts: StripFonts) -> CGFloat {
        var x = start
        let context = NSGraphicsContext.current?.cgContext
        for part in parts {
            context?.saveGState()
            if part.dim { context?.setAlpha(0.55) }
            switch part.style {
            case .segments:
                drawSegments(part.percent ?? 0, color: part.color, x: x, mid: mid)
            case .separator:
                NSColor.white.withAlphaComponent(0.14).setFill()
                NSRect(x: x + 7, y: mid - 8, width: 1, height: 16).fill()
            default:
                let font = part.font(fonts)
                drawText(part.text, at: NSPoint(x: x, y: baseline(font, mid: mid)), font: font, color: part.color, kern: part.kern)
            }
            context?.restoreGState()
            x += part.width(fonts)
        }
        return x
    }

    private func drawSegments(_ pct: Double, color: NSColor, x: CGFloat, mid: CGFloat) {
        let lit = Int(ceil(pct / 20))
        for i in 0..<5 {
            let rect = NSRect(x: x + CGFloat(i) * 5, y: mid - 6, width: 3, height: 12)
            (i < lit ? color : NSColor.white.withAlphaComponent(0.16)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
        }
    }

    /// Baseline that centers cap-height glyphs (digits, "5H", "Claude") on `mid`.
    private func baseline(_ font: NSFont, mid: CGFloat) -> CGFloat {
        (mid - font.capHeight / 2).rounded()
    }

    @discardableResult
    private func drawText(_ text: String, at point: NSPoint, font: NSFont, color: NSColor, kern: CGFloat = 0) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern]
        // Without .usesLineFragmentOrigin the rect origin is the baseline; draw(at:) would use the line's bottom.
        (text as NSString).draw(with: NSRect(origin: point, size: .zero), options: [], attributes: attrs)
        return ceil((text as NSString).size(withAttributes: attrs).width)
    }
}

// Drain output while running, then terminate, kill if needed, and reap on timeout.
nonisolated private func runOutput(_ executable: String, _ arguments: [String], timeout: Double) -> Data? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardInput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do { try proc.run() } catch { return nil }
    // asyncAfter adds proportional scheduling leeway (up to 9s at this 90s
    // utility deadline). A one-shot source keeps the watchdog's leeway explicit.
    let watchdog = DispatchSource.makeTimerSource(queue: .global())
    watchdog.setEventHandler {
        if proc.isRunning {
            proc.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            }
        }
    }
    watchdog.schedule(deadline: .now() + timeout, leeway: .milliseconds(50))
    watchdog.resume()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    watchdog.cancel()
    return proc.terminationStatus == 0 ? data : nil
}

@MainActor
final class Agent: NSObject, NSApplicationDelegate, NSTouchBarDelegate {
    private let lifecycle: UIRuntime
    private var lifecycleObserver: NSObjectProtocol?
    #if PROVIDER_TEST
    private var testQuitObserver: NSObjectProtocol?
    #endif
    private var statusItem: NSStatusItem?
    private var bar: NSTouchBar?
    private var stripItem: NSCustomTouchBarItem?
    private var usageItem: NSCustomTouchBarItem?
    private var usageView: UsageStripView?
    private let usageID = NSTouchBarItem.Identifier("local.agents.usagetouchbar.usage")
    private var providerTimers: [String: Timer] = [:]
    private var cacheWatcher: DispatchSourceFileSystemObject?
    private var desktopWatcher: DispatchSourceFileSystemObject?
    private var desktopStamp: DesktopStamp?
    private var cacheDebounce: DispatchWorkItem?
    private var observingCache = false
    private var cacheObservationPending = false
    private var notifications = UsageNotifications(ledgerURL: Runtime.ledger)
    private var notificationItem: NSMenuItem?
    private var visible = false
    private var autoSuppressed = false
    private var activeProviders: Set<String> = []
    private var activityKnown = false
    private var activeSince: TimeInterval?
    #if PROVIDER_TEST
    private var activityTimers: [Timer] = []
    #endif
    private var cacheReady = false
    private var inFlight: Set<String> = []
    private struct TapRefresh {
        var requirements: [String: TapRequirement]
        var failures: [String] = []
    }
    private struct TapRequirement {
        var earliest: Date
        var previousFive: Date
        var previousWeek: Date
        var externalAttempt = false
        var lastCompleted: Date?
    }
    private struct DesktopStamp: Equatable {
        var inode: UInt64
        var modified: Date
        var bytes: UInt64
    }
    private var tapSequence = 0
    private var taps: [Int: TapRefresh] = [:]
    private var runningStarted: [String: Date] = [:]
    private var pending: [String: String] = [:]
    private var runningReason: [String: String] = [:]
    private var observers: [NSObjectProtocol] = []
    private let eventLog = EventLog(url: Runtime.events, limit: Runtime.eventLogLimit)
    // Cache re-reads that changed nothing on screen since the last logged one.
    private var quietCacheReads = 0

    private func event(_ name: String, provider: String = "", detail: String = "") {
        eventLog.append(["time": Date().timeIntervalSince1970, "event": name, "provider": provider, "detail": detail])
    }
    private var resetTimer: Timer?
    private var clockTimer: Timer?
    private var coveredSince: Date?
    private var reclaimTimer: Timer?
    private var pendingWhilePaused: Set<String> = []
    private var healthItems: [NSMenuItem] = []

    init(runtime: UIRuntime) {
        lifecycle = runtime
        super.init()
    }

    // Idle: the launcher reports no provider work. Automatic acquisition, reset and clock timers
    // and gap warnings pause; explicit Show and Refresh still work. Unknown activity (no launcher
    // state yet) keeps the previous always-polling behaviour.
    private var paused: Bool { activityKnown && activeProviders.isEmpty }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if PROVIDER_TEST
        let view = UsageStripView(frame: .zero)
        // The owner's Touch Bar width, so test taps land on the same tiles.
        view.frame = NSRect(x: 0, y: 0, width: 621, height: 30)
        wireStrip(view)
        usageView = view
        #else
        _ = loadDFR()
        dfrCloseBox(true)
        installStatusItem()
        installTouchBar()
        #endif
        notifications.changed = { [weak self] in
            guard let self else { return }
            self.notificationItem?.title = self.notifications.status
            self.evaluateWarnings()
        }
        notifications.report = { [weak self] name, detail in self?.event(name, detail: detail) }
        notifications.start()
        #if PROVIDER_TEST
        if CommandLine.arguments.contains("--notification-delivery") { notifications.requestPermission() }
        #endif
        #if PROVIDER_TEST
        installTestActivity()
        #endif
        event("launch", detail: lifecycle.record.launchMode)
        // The launcher owns detection; its state file says which providers are working.
        lifecycleObserver = DistributedNotificationCenter.default().addObserver(
            forName: LifecycleNotification.stateChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.consumeLifecycleState() }
        }
        #if PROVIDER_TEST
        testQuitObserver = DistributedNotificationCenter.default().addObserver(
            forName: LifecycleNotification.testQuit, object: nil, queue: .main
        ) { _ in Task { @MainActor in NSApp.terminate(nil) } }
        #endif
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didWake() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.notifications.refreshPermission() }
        })
        consumeLifecycleState()
        loadCache()
        watchCache()
        watchDesktop()
        updateClock()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quit stays quit until new provider work or a manual open; the launcher reads this intent.
        do {
            try lifecycle.recordQuit()
            event("quit-intent", detail: "recorded")
            eventLog.flush()
            return .terminateNow
        } catch {
            event("quit-intent-failed", detail: "intent could not be written")
            eventLog.flush()
            #if !PROVIDER_TEST
            let alert = NSAlert()
            alert.messageText = "Usage Touch Bar could not record Quit"
            alert.informativeText = "The app is still running. Try Quit again after checking its local state folder."
            alert.alertStyle = .warning
            alert.runModal()
            #endif
            return .terminateCancel
        }
    }

    private func consumeLifecycleState() {
        guard let state = LifecycleFiles.readState(for: lifecycle.session) else { return }
        lifecycle.consume(state)
        applyHarness(Set(state.activeProviders).intersection(harnessNames), force: !activityKnown)
    }

    // Countdowns, the pace tick and the stale label move with the clock, not with refreshes;
    // while idle and hidden nothing on screen needs them.
    private func updateClock() {
        updateReclaim()
        if paused && !visible {
            clockTimer?.invalidate()
            clockTimer = nil
            return
        }
        guard clockTimer == nil else { return }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.usageView?.needsDisplay = true
                self?.observeCache()
                self?.updateHealth()
            }
        }
        clockTimer?.tolerance = 5
        usageView?.needsDisplay = true
        updateHealth()
    }

    private func didWake() {
        consumeLifecycleState()
        event("wake")
        watchDesktop()
        // Waking while idle never fetches; waking with work restarts the gap-warning grace.
        guard !paused else { return }
        if !activeProviders.isEmpty { activeSince = ProcessInfo.processInfo.systemUptime }
        observeCache()
        refresh(reason: "wake"); evaluateWarnings()
    }

    #if PROVIDER_TEST
    private func installTestActivity() {
        guard let path = ProcessInfo.processInfo.environment["USAGE_TEST_ACTIVITY"] else { return }
        let url = URL(fileURLWithPath: Runtime.guarded(path))
        guard let data = try? Data(contentsOf: url), let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { fatalError("Invalid activity script") }
        for row in rows {
            guard let after = row["after"] as? Double, after >= 0, after <= 1800 else { fatalError("Invalid activity timing") }
            let timer = Timer.scheduledTimer(withTimeInterval: max(0.001, after), repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if row["wake"] as? Bool == true { self.didWake() }
                    else if row["manual"] as? Bool == true { self.refresh(reason: "manual") }
                    else if row["tap"] as? Bool == true { self.tapRefresh(source: "test") }
                    else if let x = row["tapAt"] as? Double { self.usageView?.tap(at: CGFloat(x), source: "test") }
                    else if row["reduceMotion"] as? Bool == true { self.usageView?.reduceMotionOverride = true }
                    else if let name = row["snapshot"] as? String, name.range(of: "^[a-z0-9-]{1,40}$", options: .regularExpression) != nil,
                            let view = self.usageView {
                        // Renders the strip at Touch Bar size, on the Touch Bar's black, into the test state folder.
                        view.frame = NSRect(x: 0, y: 0, width: 621, height: 30)
                        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds),
                           let canvas = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            NSGraphicsContext.saveGraphicsState()
                            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
                            NSColor.black.setFill()
                            view.bounds.fill()
                            rep.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                            NSGraphicsContext.restoreGraphicsState()
                            try? canvas.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: Runtime.state).appendingPathComponent(name + ".png"))
                        }
                        self.event("snapshot", detail: name)
                    }
                    else if row["health"] as? Bool == true, let view = self.usageView {
                        let now = Date().timeIntervalSince1970
                        self.event("health", detail: usageProviders.map { healthDescription(view[slotKey($0)], now: now) }.joined(separator: " | "))
                    }
                    else if row["permission"] as? Bool == true { self.notifications.refreshPermission() }
                    else if let providers = row["providers"] as? [String], Set(providers).isSubset(of: harnessNames) { self.applyHarness(Set(providers), force: false) }
                }
            }
            activityTimers.append(timer)
        }
    }
    #endif

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Usage"
        item.button?.toolTip = "Usage Touch Bar"
        let menu = NSMenu()
        for name in usageProviders.map({ $0.capitalized }) {
            let row = NSMenuItem(title: "\(name): waiting for usage", action: nil, keyEquivalent: "")
            row.isEnabled = false
            menu.addItem(row)
            healthItems.append(row)
        }
        menu.addItem(.separator())
        let notificationRow = NSMenuItem(title: "Enable limit notifications…", action: #selector(enableNotifications), keyEquivalent: "")
        notificationRow.target = self
        menu.addItem(notificationRow)
        notificationItem = notificationRow
        menu.addItem(withTitle: "Refresh now", action: #selector(refreshNow), keyEquivalent: "r")
        menu.addItem(withTitle: "Show on Touch Bar", action: #selector(showBar), keyEquivalent: "s")
        menu.addItem(withTitle: "Hide Touch Bar overlay", action: #selector(hideBar), keyEquivalent: "h")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    private func wireStrip(_ view: UsageStripView) {
        view.onTap = { [weak self] tile, source in self?.handleTap(tile, source: source) }
        view.onPageClose = { [weak self] provider, reason in self?.event("page-close", provider: provider, detail: reason) }
    }

    private func installTouchBar() {
        let usageView = UsageStripView(frame: .zero)
        wireStrip(usageView)
        self.usageView = usageView
        let usageItem = NSCustomTouchBarItem(identifier: usageID)
        usageItem.view = usageView
        usageItem.visibilityPriority = .high
        self.usageItem = usageItem

        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [usageID]
        self.bar = bar

        let strip = NSCustomTouchBarItem(identifier: stripID)
        let button = NSButton(image: stripGlyph(emptyMeter(), emptyMeter()), target: self, action: #selector(showBar))
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel("Usage")
        strip.view = button
        stripItem = strip
        addSystemTrayItem(strip)
        dfrSetPresence(stripID, true)
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        identifier == usageID ? usageItem : nil
    }

    private func present() {
        guard let bar else { return }
        presentBar(bar, strip: stripID)
        visible = true
        autoSuppressed = false
        event("present")
        updateClock()
    }

    @objc private func showBar() {
        refresh(reason: "automatic", whilePaused: true)
        present()
    }

    @objc private func hideBar() {
        guard let bar else { return }
        dismissBar(bar)
        visible = false
        autoSuppressed = true
        event("hide")
        updateClock()
    }

    @objc private func enableNotifications() {
        // A denied app can no longer prompt; the only way back is its Notifications settings page.
        if notifications.permissionDenied,
           let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=local.agents.usagetouchbar") {
            NSWorkspace.shared.open(url)
            return
        }
        notifications.requestPermission()
    }

    // On the strip: Claude refreshes everything; Codex and Grok open their page. On a page, any tap returns.
    private func handleTap(_ tile: String, source: String) {
        guard let view = usageView else { return }
        if view.page != nil {
            view.closePage(reason: "tap")
            return
        }
        view.press()
        if tile == "claude" {
            tapRefresh(source: source)
        } else {
            view.openPage(tile)
            event("page-open", provider: tile, detail: "tap")
            // A quiet one-provider manual refresh; its result rings on the page.
            startTap([tile])
        }
    }

    // A Touch Bar tap or menu Refresh is a manual refresh; each tile rings as its real result lands.
    private func tapRefresh(source: String) {
        event("tap", detail: source)
        startTap(usageProviders)
    }

    private func startTap(_ selected: [String]) {
        tapSequence += 1
        let sequence = tapSequence
        let now = Date()
        let providers = selected.map { ($0, usageView?[slotKey($0)]) }
        let requirements = Dictionary(uniqueKeysWithValues: providers.map { provider, row in
            return (provider, TapRequirement(earliest: runningStarted[provider] ?? now,
                                             previousFive: row?.five.fetchedAt ?? .distantPast,
                                             previousWeek: row?.week.fetchedAt ?? .distantPast,
                                             lastCompleted: row?.lastAttemptAt))
        })
        taps[sequence] = TapRefresh(requirements: requirements)
        for (provider, _) in providers where !inFlight.contains(provider) {
            refreshProvider(provider, reason: "manual")
        }
        // Also bounds a tap joining a separate status-line process or an app
        // launch that cannot finish reading the initial cache.
        DispatchQueue.main.asyncAfter(deadline: .now() + 96) { [weak self] in
            guard let self, let tap = self.taps[sequence] else { return }
            for provider in tap.requirements.keys { self.settleTap(sequence, provider, stale: "app_timeout") }
        }
    }

    private func settleTap(_ sequence: Int, _ provider: String, stale: String?) {
        guard var tap = taps[sequence], tap.requirements.removeValue(forKey: provider) != nil else { return }
        if let stale { tap.failures.append("\(provider)=\(stale)") }
        usageView?.ring(provider, stale: stale != nil)
        if !tap.requirements.isEmpty { taps[sequence] = tap; return }
        taps.removeValue(forKey: sequence)
        event("tap-feedback", detail: tap.failures.isEmpty ? "fresh" : "stale " + tap.failures.sorted().joined(separator: " "))
    }

    private func resolveTaps(_ provider: String, row: Provider?, fromCache: Bool = false) {
        for sequence in taps.keys.sorted() {
            guard var requirement = taps[sequence]?.requirements[provider] else { continue }
            // Grok without a usable sign-in never holds a tap amber while no Grok CLI runs.
            if provider == "grok", row?.error == "sign_in_required", !activeProviders.contains("grok") {
                settleTap(sequence, provider, stale: nil)
                continue
            }
            if !fromCache, row?.deferredBy == "fetch_in_progress" {
                requirement.externalAttempt = true
                if let start = row?.attemptStartedAt, start > (row?.lastAttemptAt ?? .distantPast) {
                    requirement.earliest = start
                }
                taps[sequence]?.requirements[provider] = requirement
            }
            if let row {
                let now = Date().timeIntervalSince1970
                let measured = row.weeklyOnly ? [(row.week, requirement.previousWeek)]
                    : [(row.five, requirement.previousFive), (row.week, requirement.previousWeek)]
                if measured.allSatisfy({ meter, previous in
                    guard let acquired = meter.fetchedAt else { return false }
                    return meter.fresh(at: now, interval: row.pollInterval)
                        && acquired > previous && acquired >= requirement.earliest
                }) {
                    settleTap(sequence, provider, stale: nil)
                    continue
                }
            }
            if requirement.externalAttempt {
                if row != nil {
                    guard let finished = row?.lastAttemptAt, finished > (requirement.lastCompleted ?? .distantPast),
                          !fromCache || finished >= requirement.earliest else { continue }
                }
            } else if fromCache { continue }
            // The reader's own manual spacing deferred the request, but the reading is still within
            // its freshness target: that is what a refresh would show, so the tap ends fresh.
            if let row, row.deferredBy == "manual_floor",
               (row.weeklyOnly ? [row.week] : [row.five, row.week]).allSatisfy({ $0.fresh(at: Date().timeIntervalSince1970, interval: row.pollInterval) }) {
                settleTap(sequence, provider, stale: nil)
                continue
            }
            let failure = row.map { $0.deferredBy ?? $0.currentFailure ?? $0.error ?? "retained_usage_not_fresh" }
            settleTap(sequence, provider, stale: failure ?? "app_timeout")
        }
    }

    @objc private func refreshNow() {
        tapRefresh(source: "menu")
    }

    private func applyHarness(_ providers: Set<String>, force: Bool) {
        activityKnown = true
        let arrived = providers.subtracting(activeProviders)
        let wasActive = !activeProviders.isEmpty
        if providers != activeProviders || force { event("detection", detail: providers.sorted().joined(separator: ",")) }
        activeProviders = providers
        if providers.isEmpty {
            // Going idle: in-flight readings finish; nothing new is scheduled until work returns.
            activeSince = nil
            for timer in providerTimers.values { timer.invalidate() }
            providerTimers.removeAll()
            resetTimer?.invalidate()
            resetTimer = nil
            pending = pending.filter { $0.value == "manual" }
        } else if !wasActive {
            // Work (re)appeared: one fresh request per provider now, and three active minutes before a gap warning (D17).
            activeSince = ProcessInfo.processInfo.systemUptime
            refresh(reason: "provider-start")
        }
        evaluateWarnings()
        for provider in arrived { refreshProvider(provider, reason: "provider-start") }
        if !providers.isEmpty && (!wasActive || force) && !autoSuppressed {
            present()
        } else if providers.isEmpty && (wasActive || force) {
            hideOverlay()
        } else if !providers.isEmpty && visible && !autoSuppressed {
            reclaimIfCovered()
        }
        updateClock()
    }

    // While work runs and the strip is shown, check every 2 s whether a native popup or another
    // app has covered it; reclaimIfCovered waits out the ten-second grace before taking it back.
    private func updateReclaim() {
        guard bar != nil, !activeProviders.isEmpty, visible, !autoSuppressed else {
            if reclaimTimer != nil { event("reclaim-watch", detail: "off") }
            reclaimTimer?.invalidate()
            reclaimTimer = nil
            coveredSince = nil
            return
        }
        guard reclaimTimer == nil else { return }
        event("reclaim-watch", detail: "on")
        reclaimTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reclaimIfCovered() }
        }
        reclaimTimer?.tolerance = 0.5
    }

    // Keep the overlay claimed while a harness is running, without cutting native popups short.
    private func reclaimIfCovered() {
        guard let bar else { return }
        if bar.isVisible {
            coveredSince = nil
            return
        }
        let since = coveredSince ?? Date()
        if coveredSince == nil { event("covered") }
        coveredSince = since
        guard Date().timeIntervalSince(since) >= reclaimGraceSeconds else { return }
        coveredSince = nil
        present()
    }

    private func hideOverlay() {
        guard let bar else { return }
        dismissBar(bar)
        visible = false
        updateClock()
    }

    private func applySlots(_ slots: [String: Provider]) {
        guard let view = usageView else { return }
        var slots = slots.filter { key, row in
            let previous = view[key]
            guard let readAt = row.readAt, let prior = previous.readAt else { return true }
            return readAt >= prior
        }
        // A cache-only reload made no request; keep the latest manual deferral it would otherwise erase.
        // An in-progress deferral ends only once this provider records a newer completed attempt.
        for key in slots.keys.sorted() {
            let previous = view[key]
            guard slots[key]?.requestReason == "cache-only",
                  key != "grok" || (slots[key]?.signInChanged != true && !previous.signInChanged
                      && slots[key]?.attemptStartedAt == previous.attemptStartedAt),
                  previous.deferredBy != "fetch_in_progress" || slots[key]?.lastAttemptAt == previous.lastAttemptAt
            else { continue }
            slots[key]?.requestReason = previous.requestReason
            slots[key]?.deferredBy = previous.deferredBy
            slots[key]?.deferredUntil = previous.deferredUntil
        }
        let resets = view.show(slots)
        (stripItem?.view as? NSButton)?.image = stripGlyph(view.claude.week, view.codex.week)
        armReset(resets)
        for provider in usageProviders {
            if let row = slots[slotKey(provider)] { scheduleProvider(provider, row: row) }
        }
        evaluateWarnings()
        updateHealth()
    }

    private func scheduleProvider(_ name: String, row: Provider?) {
        guard !paused else {
            providerTimers[name]?.invalidate()
            providerTimers[name] = nil
            return
        }
        let now = Date().timeIntervalSince1970
        let due = row?.nextRefreshAt?.timeIntervalSince1970 ?? now + 60
        // A competing reader still owns the acquisition. Cache notifications apply its
        // result promptly; retry modestly if it exits without publishing a new result.
        let minimumDelay: TimeInterval = row?.deferredBy == "fetch_in_progress" ? 2 : 0.1
        let delay = max(minimumDelay, due - now)
        // Unrelated cache writes must not keep sliding an already-scheduled busy retry.
        if row?.deferredBy == "fetch_in_progress", let timer = providerTimers[name], timer.isValid,
           timer.fireDate.timeIntervalSince1970 <= now + delay { return }
        providerTimers[name]?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refreshProvider(name, reason: "automatic") }
        }
        timer.tolerance = 0.05
        providerTimers[name] = timer
    }

    private func evaluateWarnings() {
        guard let view = usageView else { return }
        let windows = [view.claude, view.codex].flatMap { row in
            [("five_hour", row.five), ("seven_day", row.week)].map { kind, meter in
                UsageWarningWindow(provider: row.name.lowercased(), kind: kind, percent: meter.pct, reset: meter.resetsAt,
                    acquired: meter.fetchedAt?.timeIntervalSince1970, basis: meter.freshnessBasis, interval: row.pollInterval,
                    fresh: meter.isFresh, account: meter.warningAccount)
            }
        }
        let retries = Dictionary(uniqueKeysWithValues: [view.claude, view.codex].compactMap { row -> (String, Double)? in
            guard let next = [row.retryAt, row.nextRefreshAt].compactMap({ $0 }).max() else { return nil }
            return (row.name.lowercased(), next.timeIntervalSince1970)
        })
        notifications.evaluate(windows, activeSince: activityKnown ? activeSince : nil, retries: retries)
    }

    private func watchCache() {
        try? FileManager.default.createDirectory(atPath: Runtime.cache, withIntermediateDirectories: true)
        let fd = open(Runtime.cache, O_EVTONLY)
        guard fd >= 0 else { event("cache-watch-unavailable"); return }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename], queue: .main)
        watcher.setCancelHandler { close(fd) }
        watcher.setEventHandler { [weak self] in self?.debounceCacheObservation() }
        cacheWatcher = watcher
        watcher.resume()
    }

    private func watchDesktop() {
        guard desktopWatcher == nil, let history = Runtime.desktopHistory else { return }
        let fd = open(history.deletingLastPathComponent().path, O_EVTONLY)
        guard fd >= 0 else { return }
        desktopStamp = desktopFileStamp(history)
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        watcher.setCancelHandler { close(fd) }
        watcher.setEventHandler { [weak self] in
            guard let self else { return }
            let stamp = self.desktopFileStamp(history)
            if stamp != self.desktopStamp {
                self.desktopStamp = stamp
                self.debounceCacheObservation()
            }
        }
        desktopWatcher = watcher
        watcher.resume()
    }

    private func desktopFileStamp(_ url: URL) -> DesktopStamp? {
        guard let file = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = file[.systemFileNumber] as? UInt64, let modified = file[.modificationDate] as? Date,
              let bytes = file[.size] as? UInt64 else { return nil }
        return DesktopStamp(inode: inode, modified: modified, bytes: bytes)
    }

    private func debounceCacheObservation() {
        cacheDebounce?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.observeCache() }
        cacheDebounce = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: task)
    }

    private func observeCache() {
        guard cacheReady, !observingCache else { cacheObservationPending = true; return }
        observingCache = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let slots = Self.readSlots(provider: "all", reason: "automatic", cacheOnly: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.observingCache = false
                if let slots {
                    let now = Date().timeIntervalSince1970
                    let before = self.usageView?.displaySignature(now: now)
                    self.applySlots(slots)
                    for provider in usageProviders {
                        self.resolveTaps(provider, row: self.usageView?[slotKey(provider)], fromCache: true)
                    }
                    // Logged only when what the strip or a page shows changed; quiet re-reads are counted.
                    if self.usageView?.displaySignature(now: now) != before {
                        self.event("cache-observed", detail: "skipped=\(self.quietCacheReads)")
                        self.quietCacheReads = 0
                    } else {
                        self.quietCacheReads += 1
                    }
                }
                if self.cacheObservationPending {
                    self.cacheObservationPending = false
                    self.debounceCacheObservation()
                }
            }
        }
    }

    private func loadCache() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let slots = Self.readSlots(provider: "all", reason: "automatic", cacheOnly: true)
            DispatchQueue.main.async {
                guard let self else { return }
                if let slots { self.applySlots(slots); self.event("cache-render") }
                self.cacheReady = true
                if self.cacheObservationPending {
                    self.cacheObservationPending = false
                    self.debounceCacheObservation()
                }
                let queued = self.pending
                self.pending.removeAll()
                for provider in usageProviders {
                    self.refreshProvider(provider, reason: queued[provider] ?? "automatic",
                                         whilePaused: self.pendingWhilePaused.remove(provider) != nil)
                }
            }
        }
    }

    private func refresh(reason: String = "automatic", whilePaused: Bool = false) {
        for provider in usageProviders { refreshProvider(provider, reason: reason, whilePaused: whilePaused) }
    }

    private func refreshProvider(_ provider: String, reason: String, whilePaused: Bool = false) {
        // Idle pauses automatic acquisition only; manual Refresh and an explicit Show still read.
        if paused && reason != "manual" && !whilePaused { return }
        if paused, whilePaused, !cacheReady || inFlight.contains(provider) { pendingWhilePaused.insert(provider) }
        let rank = ["automatic": 0, "wake": 1, "provider-start": 2, "manual": 3]
        if !cacheReady || inFlight.contains(provider) {
            if rank[reason, default: 0] > rank[runningReason[provider] ?? "automatic", default: 0]
                && rank[reason, default: 0] >= rank[pending[provider] ?? "automatic", default: 0] {
                pending[provider] = reason
            }
            return
        }
        providerTimers[provider]?.invalidate()
        inFlight.insert(provider)
        usageView?[slotKey(provider)].loading = true
        usageView?.needsDisplay = true
        updateHealth()
        runningReason[provider] = reason
        runningStarted[provider] = Date()
        event("refresh-start", provider: provider, detail: reason)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let slots = Self.readSlots(provider: provider, reason: reason)
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight.remove(provider)
                self.runningReason.removeValue(forKey: provider)
                self.runningStarted.removeValue(forKey: provider)
                self.usageView?[slotKey(provider)].loading = false
                self.usageView?.needsDisplay = true
                if let slots {
                    self.applySlots(slots)
                    let key = slotKey(provider)
                    let row = provider == "grok" ? self.usageView?[key] : slots[key]
                    // The tap joined Swift's reader process. If it made no
                    // acquisition and returned only the automatic cooldown,
                    // evaluate the reader's separate manual allowance once.
                    let checkManual = reason != "manual" && row?.requestAttempted == false && row?.deferredBy == nil
                        && self.taps.values.contains { $0.requirements[provider] != nil }
                    if !checkManual { self.resolveTaps(provider, row: row) }
                    if reason == "manual", let row, let by = row.deferredBy {
                        // A deferred manual Refresh made no request; say so instead of "ok".
                        self.event("refresh-deferred", provider: provider, detail: "\(by) until=\(row.deferredUntil?.timeIntervalSince1970 ?? 0) next=\(row.nextRefreshAt?.timeIntervalSince1970 ?? 0)")
                    } else {
                        self.event("refresh-complete", provider: provider, detail: "\(row?.error ?? "ok") source=\(row?.source ?? "cache") retry=\(row?.retryAt?.timeIntervalSince1970 ?? 0) interval=\(row?.pollInterval ?? 0) next=\(row?.nextRefreshAt?.timeIntervalSince1970 ?? 0) five=\(row?.five.pct ?? -1) week=\(row?.week.pct ?? -1)")
                    }
                    if checkManual { self.refreshProvider(provider, reason: "manual") }
                } else {
                    self.usageView?[slotKey(provider)].currentFailure = "app_timeout"
                    self.event("refresh-timeout", provider: provider, detail: "failed/unknown; cache retained")
                    self.resolveTaps(provider, row: nil)
                    self.scheduleProvider(provider, row: nil); self.updateHealth()
                }
                let queuedShow = self.pendingWhilePaused.remove(provider) != nil
                if let next = self.pending.removeValue(forKey: provider) ?? (queuedShow ? "automatic" : nil) {
                    // Let the shared successful-request cooldown expire before draining
                    // a queued manual request; failures keep their stronger backoff.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5.1) { [weak self] in
                        self?.refreshProvider(provider, reason: next, whilePaused: queuedShow)
                    }
                }
            }
        }
    }

    private func updateHealth() {
        guard let view = usageView else { return }
        let now = Date().timeIntervalSince1970
        let descriptions = usageProviders.map { healthDescription(view[slotKey($0)], now: now) }
        for (item, description) in zip(healthItems, descriptions) { item.title = description }
        statusItem?.button?.toolTip = descriptions.joined(separator: "\n")
    }

    private func armReset(_ stamps: [TimeInterval]) {
        resetTimer?.invalidate()
        resetTimer = nil
        guard !paused else { return }
        let now = Date().timeIntervalSince1970
        guard let next = stamps.filter({ $0 > now && $0 - now < 6 * 3600 }).min() else { return }
        let delay = max(1, next - now + 1)
        resetTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    nonisolated private static func readSlots(provider selected: String, reason: String, cacheOnly: Bool = false) -> [String: Provider]? {
        var arguments = ["--format", "slots", "--provider", selected, "--refresh-reason", reason]
        if cacheOnly { arguments.append("--cache-only") }
        #if PROVIDER_TEST
        arguments += ["--test-config", Runtime.config]
        #endif
        guard let data = runOutput(scriptPath, arguments, timeout: cacheOnly ? 5 : (selected == "claude" ? 90 : 12)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var result: [String: Provider] = [:]
        for key in usageProviders.map(slotKey) { if let row = provider(obj[key]) { result[key] = row } }
        return result.isEmpty ? nil : result
    }

    nonisolated private static func provider(_ raw: Any?) -> Provider? {
        guard let row = raw as? [String: Any] else { return nil }
        let name = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return nil }
        return Provider(
            name: name,
            five: meter(row["five_hour"]),
            week: meter(row["seven_day"]),
            fetchedAt: snapshotDate(row["fetched_at"]),
            error: row["error"] as? String,
            retryAt: snapshotDate(row["retry_at"]),
            source: row["source"] as? String,
            fetchError: row["fetch_error"] as? String,
            readingSource: row["reading_source"] as? String,
            pollInterval: (row["poll_interval_seconds"] as? Double) ?? 60,
            nextRefreshAt: snapshotDate(row["next_refresh_at"]),
            recoveryState: row["recovery_state"] as? String ?? "normal",
            recoverySuccesses: row["recovery_successes"] as? Int ?? 0,
            requestInterval: (row["request_interval_seconds"] as? Double) ?? 60,
            currentFailure: (row["diagnostics"] as? [String: Any])?["current_failure"] as? String,
            requestReason: (row["request"] as? [String: Any])?["reason"] as? String,
            requestAttempted: (row["request"] as? [String: Any])?["attempted"] as? Bool ?? false,
            deferredBy: (row["request"] as? [String: Any])?["deferred_by"] as? String,
            deferredUntil: snapshotDate((row["request"] as? [String: Any])?["deferred_until"]),
            lastAttemptAt: snapshotDate(row["last_attempt_completed_at"]
                ?? (((row["diagnostics"] as? [String: Any])?["attempts"] as? [[String: Any]])?.last)?["completed_at"]),
            attemptStartedAt: snapshotDate(row["last_attempt_started_at"]),
            serverRetryAt: snapshotDate(row["server_retry_at"]),
            lastHTTPStatus: row["last_http_status"] as? Int,
            readAt: row["read_at"] as? TimeInterval,
            signInChanged: row["sign_in_changed"] as? Bool ?? false,
            signInConfigured: row["sign_in_configured"] as? Bool ?? true,
            products: productUsage(row["products"])
        )
    }

    /// A JSON number that is not a boolean.
    nonisolated private static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let double = value.doubleValue
        return double.isFinite ? double : nil
    }

    /// The pinned `products` contract; anything malformed reads as no product data ("Bot share unavailable").
    nonisolated private static func productUsage(_ raw: Any?) -> ProductUsage? {
        guard let card = raw as? [String: Any], let list = card["rows"] as? [Any],
              let bot = number(card["bot_percent"]), (0...100).contains(bot),
              let fetched = number(card["fetched_at"]), fetched > 0,
              let fresh = card["is_fresh"] as? NSNumber, CFGetTypeID(fresh) == CFBooleanGetTypeID() else { return nil }
        var rows: [(name: String, percent: Double)] = []
        for entry in list {
            guard let row = entry as? [String: Any], let name = row["product"] as? String, !name.isEmpty,
                  let percent = number(row["percent"]), (0...100).contains(percent) else { return nil }
            rows.append((name, percent))
        }
        return ProductUsage(rows: rows, botPercent: bot, fetchedAt: Date(timeIntervalSince1970: fetched), isFresh: fresh.boolValue)
    }

    nonisolated private static func meter(_ raw: Any?) -> Meter {
        guard let row = raw as? [String: Any] else { return emptyMeter() }
        let pct: Double?
        if let number = row["pct"] as? Double {
            pct = number
        } else if let number = row["pct"] as? Int {
            pct = Double(number)
        } else {
            pct = nil
        }
        let end = (row["end"] as? String) ?? ""
        let resets: TimeInterval?
        if let number = row["resets_at"] as? Double {
            resets = number
        } else if let number = row["resets_at"] as? Int {
            resets = TimeInterval(number)
        } else {
            resets = nil
        }
        return Meter(pct: pct, end: end, resetsAt: resets, color: parseColor(row["color"] as? String),
                     fetchedAt: snapshotDate(row["fetched_at"]), observedAt: snapshotDate(row["observed_at"]),
                     freshnessBasis: row["freshness_basis"] as? String ?? "unknown",
                     isFresh: row["is_fresh"] as? Bool ?? false, warningAccount: row["warning_account"] as? String,
                     unavailableReason: row["unavailable_reason"] as? String, expired: row["expired"] as? Bool ?? false)
    }
}

#if PROVIDER_TEST
extension Agent {
    /// Touch Bar label and menu health line for reader cards, through the shipping parser and rules.
    nonisolated static func runHealthLabels(input: URL, output: URL) throws {
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [String: Any]
        var results = [[String: Any]]()
        for row in raw["cases"] as! [[String: Any]] {
            guard let provider = provider(row["card"]) else { throw CocoaError(.coderInvalidValue) }
            let now = row["now"] as! Double
            let ages: [Any] = [provider.five, provider.week].map {
                windowAgeLabel($0, interval: provider.pollInterval, now: now) as Any? ?? NSNull()
            }
            results.append(["case": row["case"]!, "empty": emptyProviderLabel(provider) as Any? ?? NSNull(),
                            "ages": ages, "description": healthDescription(provider, now: now)])
        }
        try JSONSerialization.data(withJSONObject: results, options: .prettyPrinted).write(to: output, options: .atomic)
    }

    /// The tile and page models for reader cards at a strip width, through the shipping parser and builders.
    nonisolated static func runStripModel(input: URL, output: URL) throws {
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [String: Any]
        let fonts = stripFonts()
        func parts(_ list: [TilePart]) -> [String] {
            list.map { $0.style == .segments ? "[segments]" : $0.style == .separator ? "|" : $0.text }
        }
        func tones(_ list: [TilePart]) -> [String] { list.map { $0.tone + ($0.dim ? "~" : "") } }
        var results = [[String: Any]]()
        for row in raw["cases"] as! [[String: Any]] {
            let cards = row["cards"] as! [String: Any]
            let now = row["now"] as! Double
            let width = CGFloat(row["width"] as? Double ?? 621)
            var providers: [String: Provider] = [:]
            for key in tileKeys {
                guard var provider = provider(cards[slotKey(key)]) else { throw CocoaError(.coderInvalidValue) }
                // The app's own state while its first reading runs; not part of the reader card.
                provider.loading = (cards[slotKey(key)] as? [String: Any])?["loading"] as? Bool ?? false
                providers[key] = provider
            }
            let rects = tileRects(NSRect(x: 0, y: 0, width: width, height: stripHeight))
            let tiles: [[String: Any]] = tileKeys.map { key in
                let model = tileModel(key, providers[key]!, rect: rects[key]!, now: now, fonts: fonts)
                return ["key": key, "x": Double(model.rect.minX), "width": Double(model.rect.width), "level": model.level,
                        "name_shown": model.nameShown, "empty": model.empty?.text as Any? ?? NSNull(),
                        "left": parts(model.left), "right": parts(model.right),
                        "left_tones": tones(model.left), "right_tones": tones(model.right),
                        "fill": model.fill as Any? ?? NSNull(), "notch": model.notch as Any? ?? NSNull(), "stale": model.stale,
                        "fits": model.nameEnd + partsWidth(model.left, fonts) + 8 + partsWidth(model.right, fonts) + 8 <= model.rect.maxX + 0.001]
            }
            var result: [String: Any] = ["case": row["case"]!, "tiles": tiles]
            if let key = row["page"] as? String, let provider = providers[key] {
                let page = pageModel(key, provider, width: width, now: now, fonts: fonts)
                result["page"] = ["key": key, "texts": page.texts, "lead": parts(page.lead), "after": parts(page.after),
                                  "after_tones": tones(page.after), "bar": page.barPercent as Any? ?? NSNull(),
                                  "bot": page.botPercent as Any? ?? NSNull(), "bar_dim": page.barDim,
                                  "bar_width": Double(pageBarWidth(page, width: width, fonts: fonts))]
            }
            results.append(result)
        }
        try JSONSerialization.data(withJSONObject: results, options: .prettyPrinted).write(to: output, options: .atomic)
    }
}
#endif

@main
enum UsageTouchBarMain {
    static func main() {
        #if PROVIDER_TEST
        let args = CommandLine.arguments
        if args.count == 4 && ["--notification-rules", "--monitoring-rules", "--health-labels", "--strip-model"].contains(args[1]) {
            do {
                if args[1] == "--strip-model" {
                    try Agent.runStripModel(input: URL(fileURLWithPath: Runtime.guarded(args[2])), output: URL(fileURLWithPath: Runtime.guarded(args[3])))
                } else if args[1] == "--health-labels" {
                    try Agent.runHealthLabels(input: URL(fileURLWithPath: Runtime.guarded(args[2])), output: URL(fileURLWithPath: Runtime.guarded(args[3])))
                } else if args[1] == "--monitoring-rules" {
                    try runMonitoringRules(input: URL(fileURLWithPath: Runtime.guarded(args[2])), output: URL(fileURLWithPath: Runtime.guarded(args[3])))
                } else {
                try runNotificationRules(input: URL(fileURLWithPath: Runtime.guarded(args[2])), output: URL(fileURLWithPath: Runtime.guarded(args[3])))
                }
            } catch { fputs("Notification rules failed\n", stderr); exit(2) }
            return
        }
        #else
        guard !ProcessInfo.processInfo.environment.keys.contains(where: { $0.hasPrefix("USAGE_TEST_") }),
              !CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--notification-") || $0.hasPrefix("--monitoring-") || $0.hasPrefix("--health-") || $0.hasPrefix("--strip-") }) else { exit(2) }
        #endif
        // Single UI: take the instance lock before any AppKit work; a second copy exits at once.
        let runtime: UIRuntime
        do {
            guard let started = try UIRuntime.start() else { return }
            runtime = started
        } catch {
            exit(78)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let agent = Agent(runtime: runtime)
        app.delegate = agent
        objc_setAssociatedObject(app, "agent", agent, .OBJC_ASSOCIATION_RETAIN)
        app.run()
    }
}
