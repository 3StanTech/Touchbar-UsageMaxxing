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
        return URL(fileURLWithPath: state + "/events.json")
        #else
        return URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/UsageTouchBar/events.json")
        #endif
    }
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
private let weekSeconds: TimeInterval = 7 * 86400
private let limitRed = NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1)
private let staleAmber = NSColor(srgbRed: 1.0, green: 0.80, blue: 0.0, alpha: 1)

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

private let weekdayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "EEE h:mma"
    formatter.amSymbol = "am"
    formatter.pmSymbol = "pm"
    return formatter
}()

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
    var onClick: ((String) -> Void)?
    private var lastTouchAt: TimeInterval = -1
    // Tap feedback: a light sweep on tap, then a bottom progress line that runs
    // until the refresh result lands (green = every provider fresh, amber = any stale).
    private var sweepStart: TimeInterval?
    private var progressStart: TimeInterval?
    private var progressEnd: (at: TimeInterval, from: CGFloat, stale: Bool)?
    private var animationTimer: Timer?
    private static let sweepSeconds: TimeInterval = 0.35
    private static let finishSeconds: TimeInterval = 0.25

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: touchStripWidth, height: 30))
        // Touch Bar fingers arrive as direct touches, not mouse clicks; without this the strip never saw a tap.
        allowedTouchTypes = [.direct, .indirect]
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: touchStripWidth, height: 30)
    }

    func show(_ slots: [String: Provider]) -> [TimeInterval] {
        for (key, row) in slots { self[key] = row }
        needsDisplay = true
        return [claude, codex, grok].flatMap { $0.windows.compactMap { $0.1.resetsAt } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let fonts = stripFonts()
        let now = Date().timeIntervalSince1970
        let content = visibleRect.isEmpty ? bounds : bounds.intersection(visibleRect)
        guard content.width > 0 else { return }
        var weekly = grok
        if let reset = weekly.week.resetsAt, reset <= now { weekly.week = emptyMeter() }
        let rows = [claude, codex, weekly]
        let gap: CGFloat = 8
        let fixed = rows.map { layout($0, x: 0, width: content.width, barW: 0, fonts: fonts, now: now, draw: false) }
        let bars = CGFloat(fixed.reduce(0) { $0 + $1.bars })
        let fixedWidth = 2 * gap + fixed.reduce(0) { $0 + $1.width }
        let scale = min(1, content.width / (fixedWidth + bars * 18))
        let barW = min(160, floor((content.width / scale - fixedWidth) / max(1, bars) + 0.001))

        NSGraphicsContext.current?.saveGraphicsState()
        NSBezierPath(rect: content).addClip()
        let context = NSGraphicsContext.current?.cgContext
        context?.translateBy(x: content.minX, y: bounds.midY * (1 - scale))
        context?.scaleBy(x: scale, y: scale)
        var x: CGFloat = 0
        for (row, measured) in zip(rows, fixed) {
            let width = measured.width + barW * CGFloat(measured.bars)
            layout(row, x: x, width: width, barW: barW, fonts: fonts, now: now, draw: true)
            x += width + gap
        }
        NSGraphicsContext.current?.restoreGraphicsState()
        drawTapFeedback(width: content.width, now: ProcessInfo.processInfo.systemUptime)
    }

    func beginTapFeedback() {
        let now = ProcessInfo.processInfo.systemUptime
        sweepStart = now
        progressStart = now
        progressEnd = nil
        startAnimating()
    }

    func finishTapFeedback(stale: Bool) {
        guard let start = progressStart, progressEnd == nil else { return }
        // The finish fade follows the sweep, even when the result lands first.
        let at = max(ProcessInfo.processInfo.systemUptime, (sweepStart ?? 0) + Self.sweepSeconds)
        progressEnd = (at, progressFraction(elapsed: at - start), stale)
        startAnimating()
    }

    // Eases toward 85% so a slow reading still shows motion without claiming completion.
    private func progressFraction(elapsed: TimeInterval) -> CGFloat {
        CGFloat(0.85 * (1 - exp(-elapsed / 0.5)))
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
        if let start = sweepStart, now - start > Self.sweepSeconds { sweepStart = nil }
        if let end = progressEnd, now - end.at > Self.finishSeconds { progressStart = nil; progressEnd = nil }
        needsDisplay = true
        let stationary = progressEnd == nil && progressStart.map { now - $0 > 3 } == true
        if sweepStart == nil && (progressStart == nil || stationary) {
            animationTimer?.invalidate()
            animationTimer = nil
        }
    }

    private func drawTapFeedback(width: CGFloat, now: TimeInterval) {
        if let start = sweepStart {
            let t = min(1, max(0, (now - start) / Self.sweepSeconds))
            let eased = CGFloat(1 - pow(1 - t, 2))
            let band: CGFloat = 90
            NSColor.white.withAlphaComponent(0.22).setFill()
            NSBezierPath(roundedRect: NSRect(x: -band + eased * (width + band), y: 0, width: band, height: bounds.height), xRadius: 6, yRadius: 6).fill()
        }
        guard let start = progressStart else { return }
        var fraction = progressFraction(elapsed: now - start)
        var alpha: CGFloat = 1
        var color = NSColor(srgbRed: 0.36, green: 0.79, blue: 0.65, alpha: 1)
        if let end = progressEnd, now >= end.at {
            let t = CGFloat(min(1, max(0, (now - end.at) / Self.finishSeconds)))
            fraction = end.from + (1 - end.from) * t
            alpha = 1 - t
            if end.stale { color = NSColor(srgbRed: 0.94, green: 0.62, blue: 0.15, alpha: 1) }
        }
        color.withAlphaComponent(alpha).setFill()
        NSRect(x: 0, y: 0, width: width * fraction, height: 2).fill()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override func touchesBegan(with event: NSEvent) {
        guard !event.touches(matching: .began, in: self).filter({ $0.type == .direct }).isEmpty else { return }
        lastTouchAt = ProcessInfo.processInfo.systemUptime
        onClick?("touch")
    }

    override func mouseDown(with event: NSEvent) {
        // A touch may also be delivered as a synthesized click; count it once.
        guard ProcessInfo.processInfo.systemUptime - lastTouchAt > 0.5 else { return }
        onClick?("mouse")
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

    /// Lays out one provider left to right. With `draw: false` it only measures:
    /// the returned width excludes the pills, and `bars` says how many pills share `barW`.
    @discardableResult
    private func layout(
        _ provider: Provider, x originX: CGFloat, width: CGFloat, barW: CGFloat,
        fonts: StripFonts, now: TimeInterval, draw: Bool
    ) -> (width: CGFloat, bars: Int) {
        let rect = NSRect(x: originX, y: 0, width: width, height: bounds.height)
        if draw {
            NSGraphicsContext.current?.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
        }
        defer { if draw { NSGraphicsContext.current?.restoreGraphicsState() } }
        let dim = NSColor.white.withAlphaComponent(0.62)
        let faint = NSColor.white.withAlphaComponent(0.42)
        let mid = rect.midY
        let barH: CGFloat = 6
        var bars = 0
        var x = originX + 4

        func text(_ string: String, _ font: NSFont, _ color: NSColor, kern: CGFloat = 0) -> CGFloat {
            if draw {
                return drawText(string, at: NSPoint(x: x, y: baseline(font, mid: mid)), font: font, color: color, kern: kern)
            }
            return textWidth(string, font, kern: kern)
        }

        if draw {
            markColor(provider.name).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: mid - 4, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
        }
        x += 12
        x += text(provider.name, fonts.name, .white) + 8
        if let empty = emptyProviderLabel(provider) {
            x += text(empty, fonts.time, staleAmber) + 4
            return (x - originX, 0)
        }
        let windows = provider.weeklyOnly ? [("7D", provider.week, true)] : [("5H", provider.five, false), ("7D", provider.week, true)]
        for (index, (label, meter, weekly)) in windows.enumerated() {
            if index > 0 { x += 10 }
            let stale = meter.pct != nil && !meter.fresh(at: now, interval: provider.pollInterval)
            let age = windowAgeLabel(meter, interval: provider.pollInterval, now: now)
            if stale && draw { NSGraphicsContext.current?.cgContext.setAlpha(0.55) }
            // Segments vs. ticked pill already tell 5h from week; the label returns only when a meter is replaced by "Limit".
            if let pct = meter.pct, pct >= 100, age == nil, !provider.weeklyOnly {
                x += text(label, fonts.label, faint, kern: 0.6) + 4
                x += text("Limit", fonts.limit, limitRed) + 5
                x += text(backText(meter, weekly: weekly, now: now), fonts.time, dim)
            } else if !weekly {
                // 5h window: five thin segments, each 20% of the window, so the weekly pills get the width.
                if draw { drawSegments(meter, x: x, mid: mid) }
                x += segmentsWidth + 5
            } else {
                if draw {
                    drawBar(meter, in: NSRect(x: x, y: mid - barH / 2, width: barW, height: barH), tick: elapsedFraction(meter, now: now))
                }
                bars += 1
                x += barW + 5
            }
            if provider.weeklyOnly || age != nil || (meter.pct.map({ $0 < 100 }) ?? true) {
                let percent = provider.weeklyOnly ? exactPercent(meter.pct) : percentText(meter)
                x += text(percent, fonts.number, meter.pct == nil ? dim : meter.color)
                if let age {
                    if draw { NSGraphicsContext.current?.cgContext.setAlpha(1) }
                    x += 4
                    x += text(age, fonts.time, staleAmber)
                } else if let when = timeText(meter, weekly: weekly, now: now) {
                    x += 4
                    x += text(when, fonts.time, dim)
                }
            }
        }
        x += 4
        return (x - originX - barW * CGFloat(bars), bars)
    }

    private func timeText(_ meter: Meter, weekly: Bool, now: TimeInterval) -> String? {
        // An empty weekly `end` means the script hides that clock (Claude); keep it hidden.
        if weekly { return meter.end.isEmpty ? nil : meter.end }
        return countdown(to: meter.resetsAt, now: now) ?? (meter.end.isEmpty ? nil : meter.end)
    }

    private func backText(_ meter: Meter, weekly: Bool, now: TimeInterval) -> String {
        if !weekly, let left = countdown(to: meter.resetsAt, now: now) { return left }
        if !meter.end.isEmpty { return meter.end }
        guard let stamp = meter.resetsAt else { return "" }
        return weekdayFormatter.string(from: Date(timeIntervalSince1970: stamp))
    }

    private let segmentsWidth: CGFloat = 5 * 3 + 4 * 2

    private func drawSegments(_ meter: Meter, x: CGFloat, mid: CGFloat) {
        let lit = Int(ceil((meter.pct ?? 0) / 20))
        for i in 0..<5 {
            let rect = NSRect(x: x + CGFloat(i) * 5, y: mid - 6, width: 3, height: 12)
            (i < lit ? meter.color : NSColor.white.withAlphaComponent(0.16)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
        }
    }

    private func elapsedFraction(_ meter: Meter, now: TimeInterval) -> CGFloat? {
        guard let stamp = meter.resetsAt else { return nil }
        return CGFloat(min(1, max(0, 1 - (stamp - now) / weekSeconds)))
    }

    /// Baseline that centers cap-height glyphs (digits, "5H", "Claude") on `mid`, the pills' center line.
    private func baseline(_ font: NSFont, mid: CGFloat) -> CGFloat {
        (mid - font.capHeight / 2).rounded()
    }

    private func percentText(_ meter: Meter) -> String {
        meter.pct.map { String(format: "%.0f%%", $0.rounded()) } ?? "—"
    }

    private func exactPercent(_ pct: Double?) -> String {
        guard let pct else { return "—" }
        let value = String(pct)
        return (value.hasSuffix(".0") ? String(value.dropLast(2)) : value) + "%"
    }

    private func drawBar(_ meter: Meter, in rect: NSRect, tick: CGFloat?) {
        let radius = rect.height / 2
        NSColor.white.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        if let pct = meter.pct, pct > 0 {
            let fraction = CGFloat(min(100, max(0, pct))) / 100
            let fillW = min(rect.width, max(radius * 2, rect.width * fraction))
            meter.color.setFill()
            NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.minY, width: fillW, height: rect.height), xRadius: radius, yRadius: radius).fill()
        }
        guard let tick else { return }
        // Pace tick: how much of the week has passed. A fill past it is spending faster than the week.
        let tickRect = NSRect(x: rect.minX + rect.width * tick - 1, y: rect.minY - 3, width: 2, height: rect.height + 6)
        NSColor.black.setFill()
        NSBezierPath(roundedRect: tickRect.insetBy(dx: -1, dy: -0.5), xRadius: 1.5, yRadius: 1.5).fill()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: tickRect, xRadius: 1, yRadius: 1).fill()
    }

    private func textWidth(_ text: String, _ font: NSFont, kern: CGFloat = 0) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font, .kern: kern]).width)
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
    private var diagnosticRows: [[String: Any]] = []

    private func event(_ name: String, provider: String = "", detail: String = "") {
        let url = Runtime.events
        if diagnosticRows.isEmpty, let data = try? Data(contentsOf: url),
           let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            diagnosticRows = Array(rows.suffix(199))
        }
        diagnosticRows.append(["time": Date().timeIntervalSince1970, "event": name, "provider": provider, "detail": detail])
        diagnosticRows = Array(diagnosticRows.suffix(200))
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: diagnosticRows) { try? data.write(to: url, options: .atomic) }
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
        usageView = UsageStripView(frame: .zero)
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
            return .terminateNow
        } catch {
            event("quit-intent-failed", detail: "intent could not be written")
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
                    else if let name = row["snapshot"] as? String, name.range(of: "^[a-z0-9-]{1,40}$", options: .regularExpression) != nil,
                            let view = self.usageView {
                        // Renders the strip at Touch Bar size into the test state folder.
                        view.frame = NSRect(x: 0, y: 0, width: 621, height: 30)
                        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?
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

    private func installTouchBar() {
        let usageView = UsageStripView(frame: .zero)
        usageView.onClick = { [weak self] source in
            self?.tapRefresh(source: source)
        }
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

    // A Touch Bar tap or menu Refresh is a manual refresh with strip feedback that ends on the real result.
    private func tapRefresh(source: String) {
        tapSequence += 1
        let sequence = tapSequence
        let now = Date()
        let providers = usageProviders.map { ($0, usageView?[slotKey($0)]) }
        let requirements = Dictionary(uniqueKeysWithValues: providers.map { provider, row in
            return (provider, TapRequirement(earliest: runningStarted[provider] ?? now,
                                             previousFive: row?.five.fetchedAt ?? .distantPast,
                                             previousWeek: row?.week.fetchedAt ?? .distantPast,
                                             lastCompleted: row?.lastAttemptAt))
        })
        taps[sequence] = TapRefresh(requirements: requirements)
        usageView?.beginTapFeedback()
        event("tap", detail: source)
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
        if !tap.requirements.isEmpty { taps[sequence] = tap; return }
        taps.removeValue(forKey: sequence)
        if sequence == tapSequence { usageView?.finishTapFeedback(stale: !tap.failures.isEmpty) }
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
                    self.applySlots(slots)
                    for provider in usageProviders {
                        self.resolveTaps(provider, row: self.usageView?[slotKey(provider)], fromCache: true)
                    }
                    self.event("cache-observed")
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
            signInConfigured: row["sign_in_configured"] as? Bool ?? true
        )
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
}
#endif

@main
enum UsageTouchBarMain {
    static func main() {
        #if PROVIDER_TEST
        let args = CommandLine.arguments
        if args.count == 4 && ["--notification-rules", "--monitoring-rules", "--health-labels"].contains(args[1]) {
            do {
                if args[1] == "--health-labels" {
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
              !CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--notification-") || $0.hasPrefix("--monitoring-") || $0.hasPrefix("--health-") }) else { exit(2) }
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
