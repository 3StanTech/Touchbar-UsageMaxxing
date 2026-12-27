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
            guard let handle = try? FileHandle(forUpdating: url) else { return Self.report("open failed") }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd() else { return Self.report("seek failed") }
            var row = line
            // A row left partial by an earlier failed write is closed off, so this one starts on its own line.
            if size > 0 {
                do {
                    try handle.seek(toOffset: size - 1)
                    if try handle.read(upToCount: 1) != Data([0x0A]) { row.insert(0x0A, at: 0) }
                    try handle.seek(toOffset: size)
                } catch { return Self.report("seek failed") }
            }
            do {
                try handle.write(contentsOf: row)
            } catch {
                // Cut a partial row back off; if that fails too, the next row starts on a new line.
                do { try handle.truncate(atOffset: size) } catch { Self.report("truncate failed") }
                return Self.report("write failed")
            }
            guard size + UInt64(row.count) > limit else { return }
            // rename(2) replaces the older file in one step; on failure the older file stays.
            if rename(url.path, url.appendingPathExtension("1").path) != 0 { Self.report("rotate failed: errno \(errno)") }
        }
    }

    /// The app log cannot record its own failures; they go to the system log.
    private static func report(_ what: String) {
        NSLog("UsageTouchBar event log %@", what)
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
        return age >= 0 && age <= freshLimit(interval) && (resetsAt.map { $0 > now } ?? true)
    }
}

/// A reading is fresh while it is as new as the reader's allowed pace (plus 5 s), and never once it
/// is older than the 5-minute freshness target, however slow that pace is.
func freshLimit(_ interval: TimeInterval) -> TimeInterval { min(interval + 5, 300) }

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
    var resolved = false
    var activeAccount: String?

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
    return ageText(since: meter.fetchedAt, now: now)
}

/// Grok's weekly meter as shown. After its weekly reset (elapsed here, or the reader's `expired`
/// card with the percentage cleared) it reads `7D —` until the next reading; `reset` says so.
private func shownWeek(_ provider: Provider, now: TimeInterval) -> (meter: Meter, reset: Bool) {
    let week = provider.week
    guard provider.weeklyOnly, week.expired || (week.resetsAt.map { $0 <= now } ?? false) else { return (week, false) }
    return (emptyMeter(), true)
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
private let fiveTimer = NSColor(srgbRed: 216.0/255, green: 218.0/255, blue: 222.0/255, alpha: 1)
private let weekTimer = NSColor(srgbRed: 187.0/255, green: 192.0/255, blue: 200.0/255, alpha: 1)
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
    #if PROVIDER_TEST
    formatter.locale = Locale(identifier: "en_US_POSIX")
    #endif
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

/// Text widths, remembered: layouts and every drawn frame measure the same few strings.
private let measuredWidths: NSCache<NSString, NSNumber> = {
    let cache = NSCache<NSString, NSNumber>()
    cache.countLimit = 512
    return cache
}()

private func textWidth(_ text: String, _ font: NSFont, kern: CGFloat = 0) -> CGFloat {
    let key = "\(font.fontName)|\(font.pointSize)|\(kern)|\(text)" as NSString
    if let width = measuredWidths.object(forKey: key) { return CGFloat(width.doubleValue) }
    let width = ceil((text as NSString).size(withAttributes: [.font: font, .kern: kern]).width)
    measuredWidths.setObject(NSNumber(value: Double(width)), forKey: key)
    return width
}

private func percentText(_ meter: Meter) -> String {
    meter.pct.map { String(format: "%.0f%%", $0.rounded()) } ?? "—"
}

private func weeklyPercent(_ meter: Meter) -> String {
    meter.pct.map { "\(Int($0.rounded(.down)))%" } ?? "—"
}

private func exactPercent(_ pct: Double?) -> String {
    guard let pct else { return "—" }
    let value = String(pct)
    return (value.hasSuffix(".0") ? String(value.dropLast(2)) : value) + "%"
}

/// Grok's tile keeps at most one decimal (cut, never rounded up); its page keeps the exact value.
private func tilePercent(_ pct: Double) -> String {
    exactPercent((pct * 10).rounded(.towardZero) / 10)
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
    /// False only when even the marker-only layout overflows; drawing then clips to the tile.
    var fits = true

    /// Everything drawn: texts, tones and colours, segments, fill, notch, tile colour and fit.
    var signature: String {
        let parts = ([empty].compactMap { $0 } + left + right).map(\.signature).joined(separator: ",")
        return "\(key):\(parts)|\(number(fill))|\(number(notch))|\(colorKey(color))|\(stale)|\(nameShown)|\(level)"
    }
}

private func number(_ value: Double?) -> String { value.map { String(format: "%.6f", $0) } ?? "-" }

private func colorKey(_ color: NSColor) -> String {
    guard let c = color.usingColorSpace(.sRGB) else { return color.description }
    return String(format: "%.3f/%.3f/%.3f/%.3f", c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
}

extension TilePart {
    fileprivate var signature: String {
        let shown = style == .segments ? "seg\(Int(ceil((percent ?? 0) / 20)))" : text
        return shown + tone + (dim ? "~" : "") + colorKey(color)
    }
}

/// A stale meter on a tile: a bare amber ↻. Its age in minutes is on the page and in the menu.
private let staleMark = TilePart(text: " ↻", style: .time, color: staleAmber, tone: "amber")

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
    if level < 3 {
        parts.append(.segments(five, dim: age != nil))
        parts.append(TilePart(text: " ", style: .time, color: dimWhite, tone: "dim"))
    }
    parts.append(TilePart(text: percentText(five), style: .number, color: five.pct == nil ? dimWhite : five.color,
                          tone: five.pct == nil ? "dim" : "usage", dim: age != nil))
    // Level 2: a tile whose two windows are both stale shows one ↻, on the right.
    let shared = age != nil && weekAge != nil && level >= 2
    if age != nil, !shared {
        parts.append(staleMark)
    } else if age == nil, let left = countdown(to: five.resetsAt, now: now) ?? (five.end.isEmpty ? nil : five.end) {
        parts.append(TilePart(text: " " + left, style: .time, color: fiveTimer, tone: "dim"))
    }
    return parts
}

/// Time left to the weekly reset, in one unit: whole days (`4d`), then hours (`20h`), then minutes
/// (`45m`). Without a future reset (unknown, or Grok after its reset) the label stays `7D`.
private func weeklyLeftLabel(_ week: Meter, now: TimeInterval) -> String {
    guard let stamp = week.resetsAt, stamp > now else { return "7D" }
    let seconds = Int(stamp - now)
    if seconds >= 86400 { return "\(seconds / 86400)d" }
    if seconds >= 3600 { return "\(seconds / 3600)h" }
    return "\(max(1, seconds / 60))m"
}

/// Right group: the time left to the weekly reset (`4d`) and the weekly percentage (Grok keeps one decimal until level 2, then a whole
/// percent so its name stays), or the weekly `Limit`.
private func tileRightParts(_ provider: Provider, week: Meter, level: Int, now: TimeInterval) -> [TilePart] {
    let age = windowAgeLabel(week, interval: provider.pollInterval, now: now)
    var parts: [TilePart] = []
    if level < 1 { parts.append(TilePart(text: weeklyLeftLabel(week, now: now) + " ", style: .label, color: age == nil ? weekTimer : faintWhite, tone: "faint", dim: age != nil)) }
    if let pct = week.pct {
        if pct >= 100, !provider.weeklyOnly, age == nil {
            let reset = weeklyResetText(week)
            let shown = level >= 1 ? String(reset.split(separator: " ").first ?? "") : reset
            parts.append(TilePart(text: "Limit", style: .limit, color: limitRed, tone: "limit"))
            if !shown.isEmpty { parts.append(TilePart(text: " " + shown, style: .time, color: dimWhite, tone: "dim")) }
        } else {
            parts.append(TilePart(text: provider.weeklyOnly && level < 2 ? tilePercent(pct) : weeklyPercent(week), style: .number,
                                  color: week.color, tone: "usage", dim: age != nil))
        }
    } else {
        parts.append(TilePart(text: "—", style: .number, color: dimWhite, tone: "dim"))
    }
    if age != nil { parts.append(staleMark) }
    return parts
}

/// Builds one tile. The fit ladder applies, in order, until the left and right groups clear by
/// 8 pt: (1) drop the weekly time-left label and shorten a weekly-limit reset to its day, (2) one ↻ for two stale windows,
/// and Grok's whole percent, (3) drop the five-hour segments. If that still overflows, the name gives
/// way to its marker.
private func tileModel(_ key: String, _ source: Provider, rect: NSRect, now: TimeInterval, fonts: StripFonts) -> TileModel {
    let nameEnd = rect.minX + 20 + textWidth(source.name, fonts.name) + 8
    var model = TileModel(key: key, name: source.name, rect: rect, nameEnd: nameEnd, color: source.week.color)
    // Grok after its weekly reset: `7D —` and no fill until the next reading.
    let (week, afterReset) = shownWeek(source, now: now)
    if !afterReset, let empty = emptyProviderLabel(source) {
        model.empty = TilePart(text: empty, style: .time, color: empty == "Loading" ? dimWhite : staleAmber,
                               tone: empty == "Loading" ? "dim" : "amber")
        model.fits = nameEnd + model.empty!.width(fonts) + 8 <= rect.maxX + 0.001
        return model
    }
    var provider = source
    provider.week = week
    model.color = week.color
    model.fill = week.pct.map { min(100, max(0, $0)) / 100 }
    model.notch = week.pct == nil ? nil : elapsedFraction(week, now: now)
    model.stale = windowAgeLabel(week, interval: provider.pollInterval, now: now) != nil
    model.reset = week.resetsAt
    func fits() -> Bool { model.nameEnd + partsWidth(model.left, fonts) + 8 + partsWidth(model.right, fonts) + 8 <= rect.maxX + 0.001 }
    for level in 0...3 {
        model.level = level
        model.left = tileLeftParts(provider, level: level, now: now)
        model.right = tileRightParts(provider, week: week, level: level, now: now)
        if fits() { return model }
    }
    model.nameShown = false
    model.nameEnd = rect.minX + 20
    model.fits = fits()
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
    var botDim = false
    var notch: Double? = nil
    var after: [TilePart] = []
    /// Product rows that did not fit the page width.
    var hiddenProducts = 0

    var texts: [String] { (lead + after).filter { $0.style != .segments && $0.style != .separator }.map(\.text) }
    /// Everything drawn, as `TileModel.signature`.
    var signature: String {
        let parts = (lead + after).map(\.signature).joined(separator: ",")
        return "\(key):\(parts)|\(number(barPercent))|\(colorKey(barColor))|\(barDim)|\(number(botPercent))|\(botDim)|\(number(notch))"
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
    let week = shownWeek(provider, now: now).meter
    let weekAge = windowAgeLabel(week, interval: provider.pollInterval, now: now)
    page.barPercent = week.pct
    page.barColor = week.color
    page.barDim = weekAge != nil
    page.notch = week.pct == nil ? nil : elapsedFraction(week, now: now)
    let weekText = week.pct == nil ? "—" : (provider.weeklyOnly ? exactPercent(week.pct) : weeklyPercent(week))
    let weekPart = TilePart(text: weekText, style: .number, color: week.pct == nil ? dimWhite : week.color,
                            tone: week.pct == nil ? "dim" : "usage", dim: weekAge != nil)
    let resets = week.resetsAt.map {
        TilePart(text: "resets " + resetDateFormatter.string(from: Date(timeIntervalSince1970: $0)), style: .time, color: .white, tone: "white")
    }
    if !provider.weeklyOnly {
        // Claude and Codex: both resets as clock times.
        let five = provider.five
        let fiveAge = windowAgeLabel(five, interval: provider.pollInterval, now: now)
        page.lead = [TilePart(text: "5H", style: .label, color: dimWhite, tone: "dim", gap: 6),
                     .segments(five, dim: fiveAge != nil, gap: 5),
                     TilePart(text: percentText(five), style: .number, color: five.pct == nil ? dimWhite : five.color,
                              tone: five.pct == nil ? "dim" : "usage", dim: fiveAge != nil, gap: 5)]
        if let fiveAge { page.lead.append(TilePart(text: fiveAge, style: .time, color: staleAmber, tone: "amber", gap: 4)) }
        let fiveLeft = page.lead.count
        if let reset = five.resetsAt {
            if reset > now, let left = countdown(to: reset, now: now) {
                page.lead.append(TilePart(text: left + " left", style: .time, color: .white, tone: "white", gap: 6))
            }
            page.lead.append(TilePart(text: clockFormatter.string(from: Date(timeIntervalSince1970: reset)),
                                      style: .time, color: dimWhite, tone: "dim"))
        }
        page.lead += [.separator, TilePart(text: "7D", style: .label, color: dimWhite, tone: "dim", gap: 6)]
        page.after = [TilePart(text: weekPart.text, style: .number, color: weekPart.color, tone: weekPart.tone, dim: weekPart.dim, gap: 6)]
        if let weekAge { page.after.append(TilePart(text: weekAge, style: .time, color: staleAmber, tone: "amber", gap: 6)) }
        if let reset = week.resetsAt {
            page.after.append(TilePart(text: resetDateFormatter.string(from: Date(timeIntervalSince1970: reset)),
                                       style: .time, color: dimWhite, tone: "dim"))
            if reset > now {
                let relative = TilePart(text: weeklyLeftLabel(week, now: now) + " left", style: .time, color: .white, tone: "white", gap: 6)
                if pageBarWidth(page, width: width, fonts: fonts) >= 60 + relative.width(fonts) {
                    page.after.insert(relative, at: page.after.count - 1)
                }
            }
        }
        if (five.resetsAt ?? 0) > now, pageBarWidth(page, width: width, fonts: fonts) < 60 {
            page.lead.remove(at: fiveLeft)
        }
        return page
    }
    // Grok: the weekly total with Grok Bot's share inside the fill and the other products after it.
    let products = week.pct == nil ? nil : provider.products
    // The product share ages on the same clock and freshness target as the weekly meter.
    let productsStale = products.map { products in
        guard products.isFresh, let stamp = products.fetchedAt?.timeIntervalSince1970 else { return true }
        return now - stamp < 0 || now - stamp > freshLimit(provider.pollInterval)
    } ?? false
    page.after = [weekPart]
    // A stale share shows its own age after the legend; the total's age would repeat it.
    if let weekAge, products == nil || !productsStale { page.after.append(TilePart(text: " " + weekAge, style: .time, color: staleAmber, tone: "amber")) }
    page.after.append(.separator)
    var legend: [TilePart] = []
    var rows: [TilePart] = []
    var productAge: TilePart?
    if let products {
        page.botPercent = min(products.botPercent, week.pct ?? 0)
        page.botDim = productsStale
        legend.append(TilePart(text: "Grok Bot " + exactPercent(products.botPercent), style: .number, color: grokBotBlue, tone: "bot", dim: productsStale))
        for row in products.rows where row.name != "GrokBot" && row.percent > 0 {
            let name = row.name.hasPrefix("Grok") && row.name.count > 4 ? String(row.name.dropFirst(4)) : row.name
            rows.append(TilePart(text: "  ·  \(name) \(exactPercent(row.percent))", style: .time, color: dimWhite, tone: "dim", dim: productsStale))
        }
        if productsStale { productAge = TilePart(text: " " + ageText(since: products.fetchedAt, now: now), style: .time, color: staleAmber, tone: "amber") }
    } else {
        legend.append(TilePart(text: "Bot share unavailable", style: .time, color: staleAmber, tone: "amber"))
    }
    // Keep the bar readable (60 pt): each product row is kept, in order, while it still fits;
    // rows that do not fit are counted in a trailing `+N`.
    var tail: [TilePart] = []
    if let productAge { tail.append(productAge) }
    if let resets { tail += [.separator, resets] }
    let more = { (n: Int) in TilePart(text: "  +\(n)", style: .time, color: dimWhite, tone: "dim", dim: productsStale) }
    let fixed = pageNameEnd(page.name, fonts: fonts) + partsWidth(page.lead, fonts) + 6 + 10
        + partsWidth(page.after + legend + tail, fonts)
    let room = width - fixed - 60
    func keep(_ room: CGFloat) -> [TilePart] {
        var left = room
        return rows.filter { row in
            let w = row.width(fonts)
            guard w <= left else { return false }
            left -= w
            return true
        }
    }
    var kept = keep(room)
    // When some rows give way, the `+N` takes its room first. The reserved count only grows, so
    // this ends, and the count shown is never wider than the room reserved for it.
    var reserved = 0
    while kept.count < rows.count {
        let count = max(reserved, rows.count - kept.count)
        if count == reserved { break }
        reserved = count
        kept = keep(room - more(count).width(fonts))
    }
    page.hiddenProducts = rows.count - kept.count
    page.after += legend + kept + (page.hiddenProducts > 0 ? [more(page.hiddenProducts)] : []) + tail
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
    // Any change to a row invalidates the cached tile and page layouts.
    var claude = Provider(name: "Claude", five: emptyMeter(), week: emptyMeter()) { didSet { generation += 1 } }
    var codex = Provider(name: "Codex", five: emptyMeter(), week: emptyMeter()) { didSet { generation += 1 } }
    var grok = Provider(name: "Grok", five: emptyMeter(), week: emptyMeter()) { didSet { generation += 1 } }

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
    var reduceMotionOverride = false {
        didSet { if reduceMotion { settleMotion() } }
    }
    /// While the overlay is off screen no frames are drawn; tweens still end on the clock.
    var suspended = false {
        didSet {
            guard suspended != oldValue else { return }
            // Rows that changed off screen show as they are now; no reset replays on Show,
            // and a tap queued behind a collapse does not land later.
            drawnFill.removeAll()
            drains.removeAll()
            queuedTap = nil
            needsDisplay = true
            scheduleFrames()
        }
    }
    /// What the last draw showed: `strip`, `page:<key>` or `transition:<key>`.
    private(set) var drawnPresentation = "strip"
    private var lastTouchAt: TimeInterval = -1
    private var pressStart: TimeInterval?
    private var rings: [String: (start: TimeInterval, stale: Bool)] = [:]
    private var transition: (key: String, start: TimeInterval, opening: Bool)?
    /// A tap that landed while a page was still collapsing over the tiles; it runs once they are back.
    private var queuedTap: (key: String, source: String)?
    private var pageTimer: Timer?
    private var pageInstance = 0
    private var drains: [String: (start: TimeInterval, from: Double, to: Double)] = [:]
    private struct FillState {
        var fill: Double
        var reset: TimeInterval?
        var ended: Bool
    }
    private var drawnFill: [String: FillState] = [:]
    private var frameTimer: Timer?
    private var frameInterval: TimeInterval = 0
    private var generation = 0
    private var tileCache: (generation: Int, content: NSRect, built: TimeInterval, validUntil: TimeInterval, models: [TileModel])?
    private var pageCache: (generation: Int, key: String, width: CGFloat, built: TimeInterval, validUntil: TimeInterval, model: PageModel, barWidth: CGFloat)?
    private var motionObserver: NSObjectProtocol?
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
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in if self?.reduceMotion == true { self?.settleMotion() } }
        }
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

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func show(_ slots: [String: Provider]) -> [TimeInterval] {
        for (key, row) in slots { self[key] = row }
        needsDisplay = true
        return [claude, codex, grok].flatMap { $0.windows.compactMap { $0.1.resetsAt } }
    }

    func provider(_ key: String) -> Provider { self[slotKey(key)] }

    /// What is on screen for `now` (the tiles, or the open page) at the width it is drawn,
    /// without pixels; equal signatures look the same.
    func displaySignature(now: TimeInterval) -> String {
        let fonts = stripFonts()
        let content = self.content
        let pageKey = page ?? transition?.key
        var parts: [String] = []
        // The tiles show on the strip and fade during a page transition.
        if page == nil || transition != nil {
            let rects = tileRects(content)
            parts += tileKeys.map { tileModel($0, provider($0), rect: rects[$0]!, now: now, fonts: fonts).signature }
        }
        if let pageKey, page != nil || transition?.opening == false {
            parts.append(pageModel(pageKey, provider(pageKey), width: content.width, now: now, fonts: fonts).signature)
        }
        return parts.joined(separator: "|")
    }

    // MARK: Feedback and navigation

    func press() {
        guard !reduceMotion else { return }
        pressStart = uptime
        needsDisplay = true
        scheduleFrames()
    }

    /// A provider's reading landed for a tap: green when fresh, amber when not.
    func ring(_ key: String, stale: Bool) {
        rings[key] = (uptime, stale)
        needsDisplay = true
        scheduleFrames()
    }

    func openPage(_ key: String) {
        queuedTap = nil
        pageTimer?.invalidate()
        page = key
        let now = uptime
        var start = now
        if let t = transition, !t.opening, t.key == key {
            // Reopened while closing: grow again from the size it has now.
            start = now - Self.pageSeconds * easeOutInverse(1 - easeOut((now - t.start) / Self.pageSeconds))
        }
        transition = reduceMotion ? nil : (key, start, true)
        pageInstance += 1
        let instance = pageInstance
        let timer = Timer(timeInterval: Self.pageTimeout, repeats: false) { [weak self] _ in
            // Only the page this timer was set for returns; a later page has its own.
            Task { @MainActor in if self?.pageInstance == instance { self?.closePage(reason: "timeout") } }
        }
        RunLoop.main.add(timer, forMode: .common)
        pageTimer = timer
        needsDisplay = true
        scheduleFrames()
    }

    func closePage(reason: String) {
        guard let key = page else { return }
        pageTimer?.invalidate()
        pageTimer = nil
        page = nil
        let now = uptime
        var start = now
        if let t = transition, t.opening, t.key == key {
            // Closed while opening: shrink back from the size it has now.
            start = now - Self.pageSeconds * easeOutInverse(1 - easeOut((now - t.start) / Self.pageSeconds))
        }
        transition = reduceMotion ? nil : (key, start, false)
        needsDisplay = true
        scheduleFrames()
        onPageClose?(key, reason)
    }

    /// Reduce Motion turned on: every tween ends where it was going.
    private func settleMotion() {
        pressStart = nil
        drains.removeAll()
        if transition != nil { endTransition() }
        needsDisplay = true
        scheduleFrames()
    }

    private func endTransition() {
        transition = nil
        guard let tap = queuedTap else { return }
        queuedTap = nil
        onTap?(tap.key, tap.source)
    }

    /// 60 Hz only while something tweens; a static ring until it ends; nothing while idle, while a
    /// page simply stays open, or off screen.
    private func frameDelay(at now: TimeInterval) -> TimeInterval? {
        guard !suspended else { return nil }
        if transition != nil || !drains.isEmpty || pressStart != nil || (!rings.isEmpty && !reduceMotion) { return 1.0 / 60 }
        var delays: [TimeInterval] = []
        if let end = rings.values.map({ $0.start + Self.reducedRingSeconds }).min() { delays.append(max(0.01, end - now)) }
        return delays.min()
    }

    private func scheduleFrames() {
        guard let interval = frameDelay(at: uptime) else {
            frameTimer?.invalidate()
            frameTimer = nil
            return
        }
        if frameTimer != nil, abs(frameInterval - interval) < 0.001 { return }
        frameTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.frameTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
        frameInterval = interval
    }

    private func frameTick() {
        let now = uptime
        if reduceMotion {
            pressStart = nil
            drains.removeAll()
        }
        if let start = pressStart, now - start > Self.pressSeconds { pressStart = nil }
        rings = rings.filter { ringAlpha($0.value.start, now: now) != nil }
        if let t = transition, reduceMotion || now - t.start > Self.pageSeconds { endTransition() }
        drains = drains.filter { now - $0.value.start <= Self.drainSeconds }
        needsDisplay = true
        scheduleFrames()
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

    /// What a tap at `x` does: the tile under it, and for Claude which half. A tap in a gap goes to
    /// the nearer tile. Claude splits at the exact middle of the rect it is drawn in, with no marker:
    /// the left half (`claude-refresh`) refreshes everything, the right half (`claude-page`) opens its page.
    func tapTarget(at x: CGFloat) -> String {
        let rects = tileRects(content)
        let key = tileKeys.min { a, b in
            let ra = rects[a]!, rb = rects[b]!
            return max(ra.minX - x, x - ra.maxX, 0) < max(rb.minX - x, x - rb.maxX, 0)
        } ?? "claude"
        guard key == "claude" else { return key }
        return x < rects["claude"]!.midX ? "claude-refresh" : "claude-page"
    }

    func tap(at x: CGFloat, source: String) {
        let target = tapTarget(at: x)
        // The page a target opens; the Claude refresh half opens none.
        let opens = target == "claude-page" ? "claude" : (target == "claude-refresh" ? nil : target)
        if let t = transition, !t.opening, t.key != opens {
            // The page still covers the tiles while it collapses; the tap lands once they are back.
            queuedTap = (target, source)
            return
        }
        onTap?(target, source)
    }

    override func touchesBegan(with event: NSEvent) {
        guard let touch = event.touches(matching: .began, in: self).first(where: { $0.type == .direct }) else { return }
        lastTouchAt = uptime
        tap(at: touch.location(in: self).x, source: "touch")
    }

    override func mouseDown(with event: NSEvent) {
        // A touch may also be delivered as a synthesized click; count it once.
        guard uptime - lastTouchAt > 0.5 else { return }
        tap(at: convert(event.locationInWindow, from: nil).x, source: "mouse")
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let content = self.content
        guard content.width > 0 else { return }
        let fonts = stripFonts()
        let now = Date().timeIntervalSince1970
        let uptime = self.uptime
        noteDrains(now: now, uptime: uptime)
        NSGraphicsContext.current?.saveGraphicsState()
        NSBezierPath(rect: content).addClip()
        defer { NSGraphicsContext.current?.restoreGraphicsState() }
        let press = pressAmount(now: uptime)
        if let t = transition {
            drawnPresentation = "transition:\(t.key)"
            let eased = easeOut((uptime - t.start) / Self.pageSeconds)
            drawExpanding(tileModels(content, now: now, fonts: fonts), key: t.key, progress: CGFloat(t.opening ? eased : 1 - eased),
                          press: press, content: content, now: now, uptime: uptime, fonts: fonts)
        } else if let key = page {
            drawnPresentation = "page:\(key)"
            drawPage(key, content: content, now: now, uptime: uptime, fonts: fonts)
        } else {
            drawnPresentation = "strip"
            for model in tileModels(content, now: now, fonts: fonts) { drawTile(model, press: press, uptime: uptime, fonts: fonts) }
        }
    }

    /// Tile layouts change with the rows, the width, and the clock (see `layoutExpiry`).
    private func tileModels(_ content: NSRect, now: TimeInterval, fonts: StripFonts) -> [TileModel] {
        if let cache = tileCache, cache.generation == generation, cache.content == content,
           cache.built <= now, now < cache.validUntil { return cache.models }
        let rects = tileRects(content)
        let models = tileKeys.map { tileModel($0, provider($0), rect: rects[$0]!, now: now, fonts: fonts) }
        tileCache = (generation, content, now, layoutExpiry(now), models)
        return models
    }

    /// A layout holds until the next whole second (ages, countdowns) or the next moment a window
    /// resets or a reading becomes current or passes its freshness target (which still counts as
    /// fresh at the instant itself), whichever comes first. A clock set back rebuilds it.
    private func layoutExpiry(_ now: TimeInterval) -> TimeInterval {
        var moments = [floor(now) + 1]
        for row in [claude, codex, grok] {
            var stamps = row.windows.compactMap { $0.1.fetchedAt?.timeIntervalSince1970 }
            if let stamp = row.products?.fetchedAt?.timeIntervalSince1970 { stamps.append(stamp) }
            moments += row.windows.compactMap { $0.1.resetsAt }
            moments += stamps.flatMap { [$0, $0 + freshLimit(row.pollInterval) + 0.001] }
        }
        return moments.filter { $0 > now }.min() ?? floor(now) + 1
    }

    /// The weekly fill a tile or page draws, the window it belongs to, and whether that window ended;
    /// nil while the tile shows `Loading` or `↻`.
    private func fillState(_ key: String, now: TimeInterval) -> FillState? {
        let source = provider(key)
        let (week, afterReset) = shownWeek(source, now: now)
        if !afterReset && emptyProviderLabel(source) != nil { return nil }
        let original = source.week
        return FillState(fill: week.pct.map { min(100, max(0, $0)) / 100 } ?? 0, reset: original.resetsAt,
                         ended: afterReset || original.expired || (original.resetsAt.map { $0 <= now } ?? false))
    }

    /// A weekly window that resets drains its fill to the new reading over 300 ms, through a card
    /// that cleared the reset on the way. Plain percentage changes never tween.
    private func noteDrains(now: TimeInterval, uptime: TimeInterval) {
        for key in tileKeys {
            guard let state = fillState(key, now: now) else {
                drawnFill[key] = nil
                drains[key] = nil
                continue
            }
            let previous = drawnFill[key]
            // A card without a reset keeps the window it came after.
            drawnFill[key] = FillState(fill: state.fill, reset: state.reset ?? previous?.reset, ended: state.ended)
            // A drain follows a reading that changes under it, from where the fill is drawn now.
            if let drain = drains[key], abs(drain.to - state.fill) > 0.001 {
                drains[key] = (uptime, displayedFill(key, drain.to, uptime: uptime), state.fill)
            }
            guard let previous, previous.fill > state.fill + 0.001, !reduceMotion, !suspended else { continue }
            let newWindow = (state.reset ?? 0) > (previous.reset ?? .greatestFiniteMagnitude) + 60
            let ended = state.ended || previous.ended || (previous.reset.map { $0 <= now } ?? false)
            guard newWindow || ended else { continue }
            drains[key] = (uptime, displayedFill(key, previous.fill, uptime: uptime), state.fill)
            scheduleFrames()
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
                model.color.withAlphaComponent(0.16 * alpha).setFill()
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

        // Text never leaves its tile, even when nothing more can give way.
        NSGraphicsContext.current?.saveGraphicsState()
        defer { NSGraphicsContext.current?.restoreGraphicsState() }
        NSBezierPath(rect: rect).addClip()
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
        let rightX = max(model.nameEnd, rect.maxX - 8 - partsWidth(model.right, fonts))
        drawParts(model.right, x: rightX, mid: mid, fonts: fonts)
        if !model.fits { NSBezierPath(rect: NSRect(x: rect.minX, y: rect.minY, width: max(0, rightX - 8 - rect.minX), height: rect.height)).addClip() }
        drawParts(model.left, x: model.nameEnd, mid: mid, fonts: fonts)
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
    private func drawExpanding(_ models: [TileModel], key: String, progress: CGFloat, press: CGFloat, content: NSRect,
                               now: TimeInterval, uptime: TimeInterval, fonts: StripFonts) {
        guard let start = models.first(where: { $0.key == key })?.rect else { return }
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        context?.setAlpha(1 - progress)
        context?.beginTransparencyLayer(auxiliaryInfo: nil)
        for model in models { drawTile(model, press: press, uptime: uptime, fonts: fonts) }
        context?.endTransparencyLayer()
        context?.restoreGState()
        let rect = NSRect(x: start.minX + (content.minX - start.minX) * progress, y: content.minY,
                          width: start.width + (content.width - start.width) * progress, height: stripHeight)
        NSColor.black.setFill()
        rect.insetBy(dx: -3, dy: 0).fill()
        drawTile(tileModel(key, provider(key), rect: rect, now: now, fonts: fonts), press: press, uptime: uptime, fonts: fonts)
    }

    /// The page layout, rebuilt when the rows or the width change, or when it expires (`layoutExpiry`).
    private func pageLayout(_ key: String, width: CGFloat, now: TimeInterval, fonts: StripFonts) -> (model: PageModel, barWidth: CGFloat) {
        if let cache = pageCache, cache.generation == generation, cache.key == key, cache.width == width,
           cache.built <= now, now < cache.validUntil {
            return (cache.model, cache.barWidth)
        }
        let model = pageModel(key, provider(key), width: width, now: now, fonts: fonts)
        let barWidth = max(24, pageBarWidth(model, width: width, fonts: fonts))
        pageCache = (generation, key, width, now, layoutExpiry(now), model, barWidth)
        return (model, barWidth)
    }

    private func drawPage(_ key: String, content: NSRect, now: TimeInterval, uptime: TimeInterval, fonts: StripFonts) {
        var (model, barWidth) = pageLayout(key, width: content.width, now: now, fonts: fonts)
        // A weekly reset drains the page bar just as it drains the tile.
        if drains[key] != nil, model.barPercent != nil || model.key == "grok" {
            model.barPercent = displayedFill(key, (model.barPercent ?? 0) / 100, uptime: uptime) * 100
        }
        let mid = content.midY
        let left = content.minX
        NSColor.white.withAlphaComponent(0.09).setFill()
        NSBezierPath(roundedRect: NSRect(x: left, y: content.minY + 1, width: content.width, height: stripHeight - 2), xRadius: 6, yRadius: 6).fill()
        // ‹ to go back and a divider. The page returns after 6 s with no countdown shown.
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
        markColor(model.name).setFill()
        NSBezierPath(roundedRect: NSRect(x: left + 32, y: mid - 4, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
        drawText(model.name, at: NSPoint(x: left + pageContentStart, y: baseline(fonts.name, mid: mid)), font: fonts.name, color: .white)
        var x = left + pageNameEnd(model.name, fonts: fonts)
        x = drawParts(model.lead, x: x, mid: mid, fonts: fonts)
        drawPageBar(model, in: NSRect(x: x, y: 0, width: barWidth, height: stripHeight), mid: mid)
        drawParts(model.after, x: x + barWidth + 6, mid: mid, fonts: fonts)
        drawRing(key, in: content, uptime: uptime)
    }

    private func drawPageBar(_ model: PageModel, in frame: NSRect, mid: CGFloat) {
        let height: CGFloat = model.key == "grok" ? 8 : 6
        let rect = NSRect(x: frame.minX, y: mid - height / 2, width: frame.width, height: height)
        let radius = height / 2
        let track = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor.white.withAlphaComponent(0.16).setFill()
        track.fill()
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        if model.barDim { context?.setAlpha(0.55) }
        if let pct = model.barPercent, pct > 0 {
            if model.key == "grok" {
                // In proportion and clipped to the track, so Grok Bot's share reads true against the total.
                NSGraphicsContext.current?.saveGraphicsState()
                track.addClip()
                let total = rect.width * CGFloat(min(100, pct)) / 100
                model.barColor.setFill()
                NSRect(x: rect.minX, y: rect.minY, width: total, height: height).fill()
                if let bot = model.botPercent, bot > 0 {
                    // Grok Bot's share, light blue from the start of the fill, capped at the total.
                    let width = rect.width * CGFloat(min(bot, pct)) / 100
                    grokBotBlue.withAlphaComponent(model.botDim && !model.barDim ? 0.55 : 1).setFill()
                    NSRect(x: rect.minX, y: rect.minY, width: width, height: height).fill()
                    // A divider only where other products' usage remains visible after the share.
                    if total - width >= 2 {
                        NSColor.black.setFill()
                        NSRect(x: rect.minX + width, y: rect.minY, width: 1.5, height: height).fill()
                    }
                }
                NSGraphicsContext.current?.restoreGraphicsState()
            } else {
                let fill = NSRect(x: rect.minX, y: rect.minY, width: min(rect.width, max(radius * 2, rect.width * CGFloat(min(100, pct)) / 100)), height: height)
                model.barColor.setFill()
                NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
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

    private func drawText(_ text: String, at point: NSPoint, font: NSFont, color: NSColor, kern: CGFloat = 0) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern]
        // Without .usesLineFragmentOrigin the rect origin is the baseline; draw(at:) would use the line's bottom.
        (text as NSString).draw(with: NSRect(origin: point, size: .zero), options: [], attributes: attrs)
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
final class Agent: NSObject, NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate {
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
    /// Cache-file metadata (name → `inode size mtime_ns`) behind what the strip shows, as the reader
    /// reported it; a folder event whose current metadata matches needs no re-read (D6: never opened).
    private var appliedCacheStamp: [String: String]?
    /// The Desktop history lives outside the cache folder, so its change always re-reads.
    private var forceCacheRead = false
    // Re-reads the stamp made unnecessary since the last logged cache-observed row.
    private var gatedLaunches = 0
    // Hourly cross-check of reader launches against a `ps` count.
    private var gateWindowStart = Date().timeIntervalSince1970
    private var windowGated = 0
    private var windowLaunched = 0
    private var freshnessTimer: Timer?
    private var desktopRetries = 0
    private var notifications = UsageNotifications(ledgerURL: Runtime.ledger)
    private var notificationItem: NSMenuItem?
    private var visible = false
    private var autoSuppressed = false
    private var activeProviders: Set<String> = []
    private var activityKnown = false
    private var activeSince: TimeInterval?
    #if PROVIDER_TEST
    private var activityTimers: [Timer] = []
    /// Activity rows that wait for a logged event (`on`), then run `after` seconds later, once.
    private var testTriggers: [(event: String, provider: String?, detail: String?, after: Double, row: [String: Any])] = []
    #endif
    private var cacheReady = false
    private var inFlight: Set<String> = []
    private var rechecking = Set<String>()
    private struct TapRefresh {
        var requirements: [String: TapRequirement]
        var failures: [String] = []
        /// A tap on several providers holds their rings (stale or not) for one sweep.
        var held: [String: Bool]? = nil
    }
    /// A multi-provider tap's rings play as one left-to-right sweep once every reading has
    /// settled, or at this cap; a reading that lands after the cap rings on its own.
    private static let ringSweepCap: TimeInterval = 1.5
    private static let ringSweepStep: TimeInterval = 0.06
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
        #if PROVIDER_TEST
        // Tests time intervals on the monotonic clock and chain gestures on logged events.
        eventLog.append(["time": Date().timeIntervalSince1970, "uptime": ProcessInfo.processInfo.systemUptime,
                         "event": name, "provider": provider, "detail": detail])
        fireTestTriggers(name, provider: provider, detail: detail)
        #else
        eventLog.append(["time": Date().timeIntervalSince1970, "event": name, "provider": provider, "detail": detail])
        #endif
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
            if let on = row["on"] {
                guard let on = on as? [String: Any], let name = on["event"] as? String else { fatalError("Invalid activity trigger") }
                testTriggers.append((name, on["provider"] as? String, on["detail"] as? String, after, row))
                continue
            }
            scheduleTestAction(row, after: after)
        }
    }

    private func scheduleTestAction(_ row: [String: Any], after: Double) {
        let timer = Timer.scheduledTimer(withTimeInterval: max(0.001, after), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.runTestAction(row) }
        }
        activityTimers.append(timer)
    }

    /// A trigger matches its event, and its provider and detail when given (a detail also matches
    /// a logged detail that continues after a space).
    private func fireTestTriggers(_ name: String, provider: String, detail: String) {
        let matched = testTriggers.indices.filter { i in
            let t = testTriggers[i]
            return t.event == name && (t.provider == nil || t.provider == provider)
                && (t.detail.map { detail == $0 || detail.hasPrefix($0 + " ") } ?? true)
        }
        for i in matched.reversed() {
            let trigger = testTriggers.remove(at: i)
            scheduleTestAction(trigger.row, after: trigger.after)
        }
    }

    private func runTestAction(_ row: [String: Any]) {
        if row["wake"] as? Bool == true { didWake() }
        else if row["manual"] as? Bool == true { refresh(reason: "manual") }
        else if row["tap"] as? Bool == true { tapRefresh(source: "test") }
        else if let x = row["tapAt"] as? Double { usageView?.tap(at: CGFloat(x), source: "test") }
        else if row["reduceMotion"] as? Bool == true { usageView?.reduceMotionOverride = true }
        else if let name = row["snapshot"] as? String, name.range(of: "^[a-z0-9-]{1,40}$", options: .regularExpression) != nil,
                let view = usageView {
            // Renders the strip at Touch Bar size, on the Touch Bar's black, into the test state folder.
            view.frame = NSRect(x: 0, y: 0, width: 621, height: 30)
            let file = URL(fileURLWithPath: Runtime.state).appendingPathComponent(name + ".png")
            try? FileManager.default.removeItem(at: file)
            var written = false
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds),
               let canvas = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
                NSColor.black.setFill()
                view.bounds.fill()
                rep.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                if let png = canvas.representation(using: .png, properties: [:]) {
                    written = (try? png.write(to: file)) != nil
                }
            }
            // Logged once the PNG is written, with the presentation the shared drawing path used.
            event(written ? "snapshot" : "snapshot-failed", detail: "\(name) shows=\(view.drawnPresentation)")
        }
        else if row["openMenu"] as? Bool == true {
            let menu = usageMenu()
            defer { healthItems.removeAll() }
            menu.delegate?.menuNeedsUpdate?(menu)
            event("menu-open", detail: healthItems.map { $0.title }.joined(separator: " | "))
        }
        else if row["health"] as? Bool == true, let view = usageView {
            let now = Date().timeIntervalSince1970
            event("health", detail: usageProviders.map { healthDescription(view[slotKey($0)], now: now) }.joined(separator: " | "))
        }
        else if row["permission"] as? Bool == true { notifications.refreshPermission() }
        else if let providers = row["providers"] as? [String], Set(providers).isSubset(of: harnessNames) { applyHarness(Set(providers), force: false) }
    }
    #endif

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Usage"
        item.button?.toolTip = "Usage Touch Bar"
        item.menu = usageMenu()
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateHealth()
    }

    private func usageMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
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
        return menu
    }

    private func wireStrip(_ view: UsageStripView) {
        view.onTap = { [weak self] tile, source in self?.handleTap(tile, source: source) }
        view.onPageClose = { [weak self] provider, reason in self?.event("page-close", provider: provider, detail: reason) }
    }

    private func installTouchBar() {
        let usageView = UsageStripView(frame: .zero)
        // Off screen until the overlay is first presented.
        usageView.suspended = true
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
        usageView?.suspended = false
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
        usageView?.suspended = true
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

    // On the strip: Claude's left half refreshes everything; its right half, Codex and Grok open their
    // page. On a page, any tap returns.
    private func handleTap(_ target: String, source: String) {
        guard let view = usageView else { return }
        if view.page != nil {
            view.closePage(reason: "tap")
            return
        }
        view.press()
        if target == "claude-refresh" {
            tapRefresh(source: source)
        } else {
            let tile = target == "claude-page" ? "claude" : target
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
        taps[sequence] = TapRefresh(requirements: requirements, held: providers.count > 1 ? [:] : nil)
        if providers.count > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.ringSweepCap) { [weak self] in
                guard let self, let held = self.taps[sequence]?.held else { return }
                self.taps[sequence]?.held = nil
                self.sweepRings(held)
            }
        }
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
        if tap.held != nil { tap.held?[provider] = stale != nil } else { ring(provider, stale: stale != nil) }
        if !tap.requirements.isEmpty { taps[sequence] = tap; return }
        taps.removeValue(forKey: sequence)
        if let held = tap.held { sweepRings(held) }
        event("tap-feedback", detail: tap.failures.isEmpty ? "fresh" : "stale " + tap.failures.sorted().joined(separator: " "))
    }

    /// Plays held rings Claude, Codex, Grok, 60 ms apart, so every tap looks the same.
    private func sweepRings(_ held: [String: Bool]) {
        for (step, key) in tileKeys.filter({ held[$0] != nil }).enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * Self.ringSweepStep) { [weak self] in
                self?.ring(key, stale: held[key]!)
            }
        }
    }

    private func ring(_ key: String, stale: Bool) {
        usageView?.ring(key, stale: stale)
        #if PROVIDER_TEST
        event("ring", provider: key, detail: stale ? "stale" : "fresh")
        #endif
    }

    private func recheckJoinedTap(_ provider: String) {
        guard rechecking.insert(provider).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.rechecking.remove(provider)
            let waiting = self.taps.values.compactMap { $0.requirements[provider] }.filter { $0.externalAttempt }
            guard !waiting.isEmpty else { return }
            if self.inFlight.contains(provider) {
                self.recheckJoinedTap(provider)
                return
            }
            let baseline = waiting.map { $0.lastCompleted?.timeIntervalSince1970 ?? 0 }.max() ?? 0
            self.refreshProvider(provider, reason: "manual", joinAfter: baseline)
        }
    }

    private func resolveTaps(_ provider: String, row: Provider?, fromCache: Bool = false) {
        for sequence in taps.keys.sorted() {
            guard var requirement = taps[sequence]?.requirements[provider] else { continue }
            // Grok without a usable sign-in (missing, expired or rejected) never holds a tap amber
            // while no Grok CLI runs.
            if provider == "grok", let error = row?.error, ["sign_in_required", "sign_in_expired"].contains(error),
               !activeProviders.contains("grok") {
                settleTap(sequence, provider, stale: nil)
                continue
            }
            if !fromCache, row?.deferredBy == "fetch_in_progress" {
                recheckJoinedTap(provider)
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
            if !fromCache, row?.requestReason == "manual", row?.deferredBy != "fetch_in_progress" {
                requirement.externalAttempt = false
            }
            if requirement.externalAttempt {
                if row != nil {
                    guard let finished = row?.lastAttemptAt, finished > (requirement.lastCompleted ?? .distantPast),
                          !fromCache || finished >= requirement.earliest else { continue }
                }
            } else if fromCache { continue }
            // The reader's own manual spacing deferred this tap's own request, no server wait is still
            // running, and the reading is within its freshness target: that is what a refresh would
            // show, so the tap ends fresh. A tap that joined another reading settles on that reading.
            let now = Date().timeIntervalSince1970
            if let row, !requirement.externalAttempt, row.deferredBy == "manual_floor",
               (row.serverRetryAt?.timeIntervalSince1970 ?? 0) <= now,
               (row.weeklyOnly ? [row.week] : [row.five, row.week]).allSatisfy({ $0.fresh(at: now, interval: row.pollInterval) }) {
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
        // A native popup over the strip stops its frames until the strip shows again.
        usageView?.suspended = !bar.isVisible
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
        usageView?.suspended = true
        updateClock()
    }

    /// Shows reader cards and returns the slot keys it applied (an older card than the one shown is dropped).
    @discardableResult
    private func applySlots(_ slots: [String: Provider]) -> Set<String> {
        guard let view = usageView else { return [] }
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
        // `Loading` belongs to the app's own in-flight request, which a cache card knows nothing about.
        for key in slots.keys { slots[key]?.loading = inFlight.contains(key == "week" ? "claude" : key) }
        let resets = view.show(slots)
        (stripItem?.view as? NSButton)?.image = stripGlyph(view.claude.week, view.codex.week)
        armReset(resets)
        for provider in usageProviders {
            if let row = slots[slotKey(provider)] { scheduleProvider(provider, row: row) }
        }
        evaluateWarnings()
        updateHealth()
        armFreshness()
        return Set(slots.keys)
    }

    /// The strip and the menu turn a reading stale at its freshness boundary (pace + 5 s, at most
    /// 5 minutes), not at the next minute tick.
    private func armFreshness() {
        freshnessTimer?.invalidate()
        freshnessTimer = nil
        guard let view = usageView else { return }
        let now = Date().timeIntervalSince1970
        let boundaries = [view.claude, view.codex, view.grok].flatMap { row in
            row.windows.compactMap { $0.1.fetchedAt?.timeIntervalSince1970 }.map { $0 + freshLimit(row.pollInterval) + 0.01 }
        }
        guard let next = boundaries.filter({ $0 > now }).min() else { return }
        let timer = Timer(timeInterval: next - now, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.usageView?.needsDisplay = true
                self?.updateHealth()
                self?.armFreshness()
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)  // also during menu tracking
        freshnessTimer = timer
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
        let windows = [view.claude, view.codex].filter { $0.resolved }.flatMap { row in
            [("five_hour", row.five), ("seven_day", row.week)].map { kind, meter in
                UsageWarningWindow(provider: row.name.lowercased(), kind: kind, percent: meter.pct, reset: meter.resetsAt,
                    acquired: meter.fetchedAt?.timeIntervalSince1970, basis: meter.freshnessBasis, interval: row.pollInterval,
                    fresh: meter.isFresh, account: meter.warningAccount, activeAccount: row.activeAccount)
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
                self.forceCacheRead = true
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

    /// Records what the shown cards reflect: a run's metadata for the files of the providers whose
    /// cards were applied (and, for an all-provider read, files no provider owns). Other files keep
    /// the metadata of the run that last applied them, so a write to them that this run did not show
    /// still differs and is re-read.
    private func recordStamp(_ stamp: [String: String]?, applied slots: Set<String>, unowned: Bool) {
        guard let stamp else { return }
        let owners = Set(usageProviders.filter { slots.contains(slotKey($0)) })
        let covered = { (name: String) in Self.stampOwner(name).map { owners.contains($0) } ?? unowned }
        var merged = (appliedCacheStamp ?? [:]).filter { !covered($0.key) }
        for (name, value) in stamp where covered(name) { merged[name] = value }
        appliedCacheStamp = merged
    }

    /// A Desktop change the reader could not merge (or a forced read that failed) is retried a few
    /// times 2 s apart; after that the force stays for the next folder event or minute tick.
    private func retryDesktop(_ output: ReaderOutput?, forced: Bool) {
        guard output?.desktopPending == true || (forced && output == nil) else { desktopRetries = 0; return }
        forceCacheRead = true
        guard desktopRetries < 5 else { return }
        desktopRetries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.debounceCacheObservation() }
    }

    private func countLaunch() {
        windowLaunched += 1
        noteLaunchWindow()
    }

    /// At most one `cache-gate` row an hour (D10): gated re-reads and reader launches since the last.
    private func noteLaunchWindow() {
        let now = Date().timeIntervalSince1970
        guard now - gateWindowStart >= 3600 || now < gateWindowStart else { return }
        event("cache-gate", detail: "gated=\(windowGated) launched=\(windowLaunched)")
        gateWindowStart = now
        windowGated = 0
        windowLaunched = 0
    }

    /// Which provider's run writes a cache file; nil for files no single provider owns.
    nonisolated private static func stampOwner(_ name: String) -> String? {
        if name.hasPrefix("statusline-claude-") { return "claude" }
        if name.hasPrefix("statusline-codex-") { return "codex" }
        if name.hasPrefix("statusline-grok-") || name.hasPrefix("statusline-weekly.json") { return "grok" }
        return nil
    }

    /// The reader's `cache_stamp` definition from file metadata alone (lstat; no file is opened).
    nonisolated private static func cacheStamp() -> [String: String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: Runtime.cache) else { return [:] }
        var result: [String: String] = [:]
        for name in names where name.hasPrefix("statusline-") && name.hasSuffix(".json") {
            var info = stat()
            guard lstat(Runtime.cache + "/" + name, &info) == 0 else { continue }
            let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            result[name] = "\(info.st_ino) \(info.st_size) \(modified)"
        }
        return result
    }

    nonisolated private static func parseStamp(_ raw: Any?) -> [String: String]? {
        guard let text = raw as? String else { return nil }
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            result[String(line[..<space])] = String(line[line.index(after: space)...])
        }
        return result
    }

    private func debounceCacheObservation() {
        cacheDebounce?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.observeCache() }
        cacheDebounce = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: task)
    }

    private func observeCache() {
        guard cacheReady, !observingCache else { cacheObservationPending = true; return }
        let current = Self.cacheStamp()
        if !inFlight.isEmpty {
            // A refresh in flight writes only its own provider's files over its run; those wait for
            // the stamp it reports. A change to any other file (another reader) is read now, and
            // so is a Desktop change unless Claude's own run, which observes Desktop, is in flight.
            cacheObservationPending = true
            let busy = inFlight
            let others = { (stamp: [String: String]) in stamp.filter { !busy.contains(Self.stampOwner($0.key) ?? "") } }
            let forced = forceCacheRead && !busy.contains("claude")
            if !forced {
                guard let applied = appliedCacheStamp, others(current) != others(applied) else { return }
            }
        } else if !forceCacheRead, let applied = appliedCacheStamp, current == applied {
            gatedLaunches += 1
            windowGated += 1
            #if PROVIDER_TEST
            event("cache-skip", detail: "gated=\(gatedLaunches)")
            #endif
            noteLaunchWindow()
            return
        }
        let forced = forceCacheRead
        forceCacheRead = false
        observingCache = true
        countLaunch()
        let started = Date().timeIntervalSince1970
        #if PROVIDER_TEST
        event("cache-launch", detail: "started=\(started)")
        #endif
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let output = Self.readSlots(provider: "all", reason: "automatic", cacheOnly: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.observingCache = false
                self.retryDesktop(output, forced: forced)
                if let slots = output?.slots {
                    let now = Date().timeIntervalSince1970
                    let before = self.usageView?.displaySignature(now: now)
                    self.recordStamp(output?.stamp, applied: self.applySlots(slots), unowned: true)
                    for provider in usageProviders {
                        self.resolveTaps(provider, row: self.usageView?[slotKey(provider)], fromCache: true)
                    }
                    // Logged only when what the strip or a page shows changed; quiet re-reads are counted.
                    if self.usageView?.displaySignature(now: now) != before {
                        self.event("cache-observed", detail: "skipped=\(self.quietCacheReads) gated=\(self.gatedLaunches)")
                        self.quietCacheReads = 0
                        self.gatedLaunches = 0
                    } else {
                        self.quietCacheReads += 1
                    }
                    #if PROVIDER_TEST
                    // Every applied re-read, quiet or not, so a test knows one began after its write landed,
                    // and the Codex values the strip now shows.
                    let codex = self.usageView?.codex
                    self.event("cache-read", detail: "started=\(started) codex=\(codex?.five.pct ?? -1)/\(codex?.week.pct ?? -1)")
                    #endif
                }
                if self.cacheObservationPending {
                    self.cacheObservationPending = false
                    self.debounceCacheObservation()
                }
            }
        }
    }

    private func loadCache() {
        countLaunch()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let output = Self.readSlots(provider: "all", reason: "automatic", cacheOnly: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.retryDesktop(output, forced: false)
                if let slots = output?.slots {
                    self.recordStamp(output?.stamp, applied: self.applySlots(slots), unowned: true)
                    self.event("cache-render")
                }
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

    private func refreshProvider(_ provider: String, reason: String, whilePaused: Bool = false, joinAfter: Double? = nil) {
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
        countLaunch()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let output = Self.readSlots(provider: provider, reason: reason, joinAfter: joinAfter)
            let slots = output?.slots
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight.remove(provider)
                self.runningReason.removeValue(forKey: provider)
                self.runningStarted.removeValue(forKey: provider)
                self.usageView?[slotKey(provider)].loading = false
                self.usageView?.needsDisplay = true
                if let slots {
                    // Only this provider's files: the run made no reading of the others.
                    let applied = self.applySlots(slots).intersection([slotKey(provider)])
                    self.recordStamp(output?.stamp, applied: applied, unowned: false)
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
                // Folder events during the run waited for its stamp; the gate decides now.
                if self.cacheObservationPending {
                    self.cacheObservationPending = false
                    self.debounceCacheObservation()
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

    /// The cards a reader run printed and the cache stamp it took before reading them.
    private struct ReaderOutput {
        var slots: [String: Provider]
        var stamp: [String: String]?
        /// The reader saw a Desktop change it could not merge (its cache lock was busy).
        var desktopPending = false
    }

    nonisolated private static func readSlots(provider selected: String, reason: String, cacheOnly: Bool = false, joinAfter: Double? = nil) -> ReaderOutput? {
        var arguments = ["--format", "slots", "--provider", selected, "--refresh-reason", reason]
        if cacheOnly { arguments.append("--cache-only") }
        if let joinAfter { arguments += ["--join-after", String(joinAfter)] }
        #if PROVIDER_TEST
        arguments += ["--test-config", Runtime.config]
        #endif
        guard let data = runOutput(scriptPath, arguments, timeout: cacheOnly ? 5 : (selected == "claude" ? 90 : 12)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var result: [String: Provider] = [:]
        for key in usageProviders.map(slotKey) { if let row = provider(obj[key]) { result[key] = row } }
        return result.isEmpty ? nil : ReaderOutput(slots: result, stamp: parseStamp(obj["cache_stamp"]),
                                                   desktopPending: obj["desktop_pending"] as? Bool ?? false)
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
            products: productUsage(row["products"]), resolved: true, activeAccount: row["active_account"] as? String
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
                return ["key": key, "name": model.name, "x": Double(model.rect.minX), "y": Double(model.rect.minY),
                        "width": Double(model.rect.width), "height": Double(model.rect.height), "level": model.level,
                        "name_shown": model.nameShown, "empty": model.empty?.text as Any? ?? NSNull(),
                        "empty_tone": model.empty?.tone as Any? ?? NSNull(),
                        "left": parts(model.left), "right": parts(model.right),
                        "left_tones": tones(model.left), "right_tones": tones(model.right),
                        "fill": model.fill as Any? ?? NSNull(), "notch": model.notch as Any? ?? NSNull(), "stale": model.stale,
                        "fits": model.fits]
            }
            var result: [String: Any] = ["case": row["case"]!, "tiles": tiles]
            if let key = row["page"] as? String, let provider = providers[key] {
                let page = pageModel(key, provider, width: width, now: now, fonts: fonts)
                result["page"] = ["key": key, "texts": page.texts, "lead": parts(page.lead), "after": parts(page.after),
                                  "after_tones": tones(page.after), "bar": page.barPercent as Any? ?? NSNull(),
                                  "bot": page.botPercent as Any? ?? NSNull(), "bar_dim": page.barDim, "bot_dim": page.botDim,
                                  "hidden_products": page.hiddenProducts,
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
