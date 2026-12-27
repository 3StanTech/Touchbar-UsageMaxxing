import Foundation
import UserNotifications

func usageWarningAuthorized(_ status: UNAuthorizationStatus) -> Bool {
    status == .authorized || status == .provisional
}

struct UsageWarningWindow: Codable {
    var provider: String
    var kind: String
    var percent: Double?
    var reset: Double?
    var acquired: Double?
    var basis: String
    var interval: Double
    var fresh: Bool
    var account: String?
    var activeAccount: String? = nil

    static func resolvedProviders(_ windows: [Self]) -> Set<String> {
        Set(windows.map(\.provider)).intersection(["claude", "codex"])
    }

    var hasAcquisition: Bool {
        ["api_acquisition", "desktop_acquisition", "app_server_acquisition"].contains(basis)
    }

    func warningID(now: Double) -> String? {
        let threshold: Double
        switch kind {
        case "five_hour": threshold = 90
        case "seven_day": threshold = 98
        default: return nil
        }
        guard ["claude", "codex"].contains(provider), fresh, hasAcquisition, account?.isEmpty == false,
              interval.isFinite, interval > 0,
              let percent, percent.isFinite, percent >= threshold, percent <= 100,
              let reset, reset.isFinite, reset > now, reset <= now + (kind == "five_hour" ? 18_001 : 604_801),
              let acquired, acquired.isFinite, acquired > 0, acquired <= now,
              now - acquired <= min(interval + 5, 300),
              acquired >= reset - (kind == "five_hour" ? 18_001 : 604_801) else { return nil }
        return "usage-limit.\(provider).\(kind).\(Int(reset))"
    }

    func matches(_ identifier: String, account other: String?, now: Double) -> Bool {
        guard let account, other == nil || other == account,
              let reset, reset > now else { return false }
        let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 || parts.count == 5, parts[0] == "usage-limit",
              parts[1] == provider, parts[2] == kind,
              let priorReset = Int(parts[3]), Double(priorReset) > now - 1 else { return false }
        return abs(Double(priorReset) - Double(Int(reset))) <= 1
    }
}

struct MonitoringReading: Codable {
    var percent: Double
    var acquired: Double
    var reset: Double
    var account: String? = nil
    /// The reader's allowed pace when this reading was last seen; absent in older ledgers.
    var interval: Double? = nil

    /// "Monitoring delayed" waits two and a half paces: 180 s at 30 or 60 s, 300 s at 120 s or slower,
    /// so one refused try at a slow pace is not a delay, and a real 5-minute gap always is.
    var gap: Double { min(300, max(180, 2.5 * (interval ?? 60))) }
}

struct MonitoringEpisode: Codable {
    var id: String
    var affected: [String: Double]
    var sent: Bool = false
}

struct UsageWarningLedger: Codable {
    // Older builds ignore the additive fields and still read the base ledger.
    var version = 2
    var scheduled: [String: Double] = [:]
    var intents: [String: Double] = [:]
    var nativeSeen: [String: Double] = [:]
    var warningAccounts: [String: String] = [:]
    var delivery: [String: Double] = [:]
    var readings: [String: MonitoringReading] = [:]
    var episodes: [String: MonitoringEpisode] = [:]
    enum CodingKeys: String, CodingKey { case version, scheduled, intents, nativeSeen, warningAccounts, delivery, readings, episodes }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let v = try c.decode(Int.self, forKey: .version)
        guard (1...3).contains(v) else { throw CocoaError(.fileReadCorruptFile) }
        scheduled = try c.decode([String: Double].self, forKey: .scheduled)
        if v >= 2 {
            readings = try c.decode([String: MonitoringReading].self, forKey: .readings)
            episodes = try c.decode([String: MonitoringEpisode].self, forKey: .episodes)
        }
        intents = try c.decodeIfPresent([String: Double].self, forKey: .intents) ?? [:]
        nativeSeen = try c.decodeIfPresent([String: Double].self, forKey: .nativeSeen) ?? [:]
        warningAccounts = try c.decodeIfPresent([String: String].self, forKey: .warningAccounts) ?? [:]
        delivery = try c.decodeIfPresent([String: Double].self, forKey: .delivery) ?? [:]
        guard [scheduled, intents, nativeSeen, delivery].allSatisfy({ $0.values.allSatisfy { $0.isFinite && $0 > 0 } }),
              readings.values.allSatisfy({ $0.percent.isFinite && (0...100).contains($0.percent) && $0.acquired.isFinite && $0.acquired > 0 && $0.reset.isFinite
                  && ($0.interval.map { $0.isFinite && $0 > 0 } ?? true) }),
              episodes.allSatisfy({ ["claude", "codex"].contains($0.key) && $0.value.id.hasPrefix("usage-monitoring-gap/" + $0.key + "/") && !$0.value.affected.isEmpty && $0.value.affected.allSatisfy({ ["five_hour", "seven_day"].contains($0.key) && $0.value.isFinite && $0.value > 0 }) })
        else { throw CocoaError(.fileReadCorruptFile) }
    }
    static func load(_ url: URL) throws -> UsageWarningLedger {
        guard FileManager.default.fileExists(atPath: url.path) else { return UsageWarningLedger() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    /// A ledger that exists but does not decode is copied aside as
    /// `<name>.corrupt-<unix seconds>-<random>` and atomically replaced by a fresh one, so warnings
    /// keep working; a warning for the current window may repeat once. Until the replacement lands
    /// the corrupt file stays in place, so an interrupted repair is repeated at the next start, and
    /// the random part keeps a repeat in the same second from colliding with the earlier copy.
    /// A file that cannot be read, copied or replaced still throws.
    static func loadRepairing(_ url: URL) throws -> (ledger: UsageWarningLedger, repairedTo: URL?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (UsageWarningLedger(), nil) }
        let data = try Data(contentsOf: url)
        if let ledger = try? JSONDecoder().decode(Self.self, from: data) { return (ledger, nil) }
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
        try data.write(to: aside, options: .withoutOverwriting)
        let fresh = UsageWarningLedger()
        try fresh.save(url)
        return (fresh, aside)
    }
    func save(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
    mutating func remember(_ id: String, now: Double) {
        if scheduled[id] == nil { scheduled[id] = now }
    }

    func handled(_ window: UsageWarningWindow, now: Double) -> Bool {
        [scheduled, intents, nativeSeen].contains { entries in
            entries.keys.contains { window.matches($0, account: warningAccounts[$0], now: now) }
        }
    }

    func nativeID(for period: String, inFlight: Bool = false) -> String {
        if inFlight || scheduled[period] != nil || intents[period] != nil || nativeSeen[period] != nil {
            return period + "." + UUID().uuidString
        }
        return period
    }

    mutating func recordNative(_ id: String, scheduledAt: Double?, deliveredAt: Double?, account: String?, now: Double) {
        if let scheduledAt, scheduledAt > 0, scheduledAt <= now { remember(id, now: scheduledAt) }
        intents.removeValue(forKey: id)
        if nativeSeen[id] == nil { nativeSeen[id] = now }
        if let deliveredAt, deliveredAt > 0, deliveredAt <= now, delivery[id] == nil { delivery[id] = deliveredAt }
        if let account, id.hasPrefix("usage-limit.") { warningAccounts[id] = account }
        for provider in episodes.keys where episodes[provider]?.id == id { episodes[provider]?.sent = true }
    }

    mutating func observe(_ windows: [UsageWarningWindow], now: Double) {
        for w in windows {
            guard ["claude", "codex"].contains(w.provider), ["five_hour", "seven_day"].contains(w.kind) else { continue }
            let key = w.provider + "/" + w.kind
            if readings[key]?.account != (w.activeAccount ?? w.account) { readings.removeValue(forKey: key) }
            // The same reading keeps its age, but its gap follows the pace the reader now has.
            if let acquired = w.acquired, readings[key]?.acquired == acquired, w.interval.isFinite, w.interval > 0 {
                readings[key]?.interval = w.interval
            }
            guard let account = w.account, w.hasAcquisition,
                  let pct = w.percent, pct.isFinite, (0...100).contains(pct),
                  let acquired = w.acquired, acquired.isFinite, acquired > 0, acquired <= now,
                  acquired > (readings[key]?.acquired ?? 0) else { continue }
            if let reset = w.reset, reset.isFinite, reset > now {
                readings[key] = MonitoringReading(percent: pct, acquired: acquired, reset: reset, account: account,
                                                  interval: w.interval.isFinite && w.interval > 0 ? w.interval : nil)
            } else {
                readings.removeValue(forKey: key)
            }
        }
        readings = readings.filter { $0.value.account != nil && $0.value.reset > now && now - $0.value.acquired < 8 * 86400 }
        scheduled = scheduled.filter { now - $0.value < 8 * 86400 }
        intents = intents.filter { now - $0.value < 8 * 86400 }
        nativeSeen = nativeSeen.filter { now - $0.value < 8 * 86400 }
        warningAccounts = warningAccounts.filter { scheduled[$0.key] != nil || intents[$0.key] != nil || nativeSeen[$0.key] != nil }
        delivery = delivery.filter { scheduled[$0.key] != nil || nativeSeen[$0.key] != nil }
        for (provider, episode) in episodes {
            let remaining = episode.affected.filter { kind, acquired in
                guard let reading = readings[provider + "/" + kind] else { return false }
                return reading.acquired <= acquired && reading.reset > now
            }
            if remaining.isEmpty { episodes.removeValue(forKey: provider) }
        }
    }
    func eligible(_ provider: String, now: Double, activeAge: Double?) -> [String: MonitoringReading] {
        guard let activeAge, activeAge >= 180 else { return [:] }
        var result: [String: MonitoringReading] = [:]
        for kind in ["five_hour", "seven_day"] {
            if let r = readings[provider + "/" + kind], r.acquired <= now, now - r.acquired >= r.gap,
               r.reset > now, r.percent >= (kind == "five_hour" ? 88 : 97) { result[kind] = r }
        }
        return result
    }
    mutating func prepare(_ provider: String, eligible: [String: MonitoringReading]) -> String? {
        guard !eligible.isEmpty else { return nil }
        var episode = episodes[provider] ?? MonitoringEpisode(id: "usage-monitoring-gap/" + provider + "/" + UUID().uuidString, affected: [:])
        for (kind, reading) in eligible where episode.affected[kind] == nil { episode.affected[kind] = reading.acquired }
        episodes[provider] = episode
        return episode.sent ? nil : episode.id
    }
}

@MainActor
final class UsageNotifications: NSObject, UNUserNotificationCenterDelegate {
    let center = UNUserNotificationCenter.current()
    let ledgerURL: URL
    var ledger = UsageWarningLedger()
    var inFlight = Set<String>()
    private var inFlightLimits: [String: String] = [:]
    var ready = false
    var status = "Usage notifications: checking permission"
    var changed: (() -> Void)?
    var report: ((String, String) -> Void)?
    private var ledgerError = false
    private var pendingRepairReport: String?
    private var windows: [UsageWarningWindow] = []
    private var activeSince: TimeInterval?
    private var retries: [String: Double] = [:]
    private var generation = 0
    private var gapTimer: Timer?
    private var gapPermission: UNAuthorizationStatus = .notDetermined
    private var reportedPermission: UNAuthorizationStatus?
    var permissionDenied: Bool { gapPermission == .denied }

    init(ledgerURL: URL) {
        self.ledgerURL = ledgerURL
        super.init()
        center.delegate = self
        do {
            let loaded = try UsageWarningLedger.loadRepairing(ledgerURL)
            ledger = loaded.ledger
            pendingRepairReport = loaded.repairedTo?.lastPathComponent
        } catch { ledgerError = true; status = "Usage notifications: ledger unreadable" }
    }
    @discardableResult private func save() -> Bool {
        guard !ledgerError else { return false }
        do { try ledger.save(ledgerURL); return true }
        catch {
            ledgerError = true; gapTimer?.invalidate()
            status = "Usage notifications: ledger write failed"; changed?()
            report?("notification-ledger-error", "write failed; scheduling stopped")
            return false
        }
    }
    func start() {
        // report is assigned after init, so a repair made while loading is logged here, once.
        if let aside = pendingRepairReport {
            pendingRepairReport = nil
            report?("notification-ledger-repaired", aside)
        }
        Task { @MainActor in
            await reconcileNativeNotifications()
            for id in ledger.intents.keys {
                report?("notification-delivery-unconfirmed", "\(id) scheduled=unknown delivered=unknown")
            }
            ready = true
            refreshPermission()
        }
    }
    func refreshPermission() {
        Task { @MainActor in
            let settings = await center.notificationSettings()
            gapPermission = settings.authorizationStatus
            // Every app switch re-checks permission; log only changes so the capped
            // diagnostic history keeps its refresh events.
            if reportedPermission != settings.authorizationStatus {
                reportedPermission = settings.authorizationStatus
                report?("notification-authorization", String(settings.authorizationStatus.rawValue))
            }
            if !ledgerError {
                switch settings.authorizationStatus {
                case .authorized, .provisional: status = "Usage notifications: enabled"
                case .denied: status = "Usage notifications: off — open System Settings…"
                default: status = "Enable usage notifications…"
                }
            }
            changed?()
            evaluateCurrent()
        }
    }
    func requestPermission() {
        Task { @MainActor in
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { refreshPermission(); return }
            do { _ = try await center.requestAuthorization(options: [.alert]) }
            catch { report?("notification-permission-error", "request failed") }
            refreshPermission()
        }
    }
    func evaluate(_ windows: [UsageWarningWindow], activeSince: TimeInterval?, retries: [String: Double]) {
        self.windows = windows; self.activeSince = activeSince; self.retries = retries
        generation += 1
        evaluateCurrent()
    }
    private func evaluateCurrent() {
        gapTimer?.invalidate(); gapTimer = nil
        guard ready, !ledgerError else { return }
        let now = Date().timeIntervalSince1970
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let before = try? encoder.encode(ledger)
        ledger.observe(windows, now: now)
        if before != (try? encoder.encode(ledger)), !save() { return }
        for window in windows {
            guard let period = window.warningID(now: now), let account = window.account,
                  !ledger.handled(window, now: now),
                  !inFlightLimits.contains(where: { window.matches($0.key, account: $0.value, now: now) }) else { continue }
            let id = ledger.nativeID(for: period, inFlight: inFlightLimits[period] != nil)
            inFlightLimits[id] = account
            Task { @MainActor in
                defer { inFlightLimits.removeValue(forKey: id) }
                let settings = await center.notificationSettings()
                let now = Date().timeIntervalSince1970
                guard usageWarningAuthorized(settings.authorizationStatus), !ledgerError,
                      let current = self.windows.first(where: {
                          $0.warningID(now: now) != nil && $0.matches(id, account: account, now: now)
                      }),
                      !ledger.handled(current, now: now),
                      let percent = current.percent, let reset = current.reset else { return }
                let content = UNMutableNotificationContent()
                content.title = "\(current.provider.capitalized) \(current.kind == "five_hour" ? "5-hour" : "weekly") usage warning"
                content.body = "\(String(format: "%.1f", percent))% used. Resets \(Date(timeIntervalSince1970: reset).formatted(date: .abbreviated, time: .shortened))."
                await schedule(id, content: content, provider: nil, window: current)
            }
        }
        guard let activeSince else { return }
        let activeAge = ProcessInfo.processInfo.systemUptime - activeSince
        let resolved = UsageWarningWindow.resolvedProviders(windows)
        for provider in resolved {
            let eligible = ledger.eligible(provider, now: now, activeAge: activeAge)
            let beforeEpisode = try? encoder.encode(ledger)
            let prepared = ledger.prepare(provider, eligible: eligible)
            // Membership must persist even when this provider's episode was already
            // sent or permission is temporarily unavailable.
            if beforeEpisode != (try? encoder.encode(ledger)), !save() { return }
            guard usageWarningAuthorized(gapPermission), let id = prepared,
                  ledger.intents[id] == nil, !inFlight.contains(id) else { continue }
            inFlight.insert(id)
            let captured = generation
            Task { @MainActor in
                let settings = await center.notificationSettings()
                let currentNow = Date().timeIntervalSince1970
                let age = self.activeSince.map { ProcessInfo.processInfo.systemUptime - $0 }
                let current = ledger.eligible(provider, now: currentNow, activeAge: age)
                if captured != generation { inFlight.remove(id); evaluateCurrent(); return }
                guard !ledgerError, usageWarningAuthorized(settings.authorizationStatus),
                      !current.isEmpty, ledger.episodes[provider]?.id == id, ledger.episodes[provider]?.sent == false else { inFlight.remove(id); return }
                let content = UNMutableNotificationContent()
                content.title = "\(provider.capitalized) usage monitoring delayed"
                let details = current.keys.sorted().map { kind in
                    let r = current[kind]!
                    return "\(kind == "five_hour" ? "5-hour" : "weekly") last known \(String(format: "%.1f", r.percent))% (\(Int(currentNow-r.acquired))s ago)"
                }.joined(separator: "; ")
                let retry = retries[provider].map { "; next retry \(Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .standard))" } ?? "; next retry unknown"
                content.body = details + retry + ". Current usage is unknown."
                await schedule(id, content: content, provider: provider)
            }
        }
        // One one-shot timer, independent of reader deadlines. No due-now spin when
        // permission is absent or an episode has already been sent.
        var delays = [Double]()
        for provider in resolved {
            for kind in ["five_hour", "seven_day"] {
                guard let r = ledger.readings[provider + "/" + kind], r.reset > now,
                      r.percent >= (kind == "five_hour" ? 88 : 97) else { continue }
                delays.append(r.reset - now)
                let due = max(r.acquired + r.gap - now, 180 - activeAge)
                if due > 0 && (ledger.episodes[provider]?.sent != true || ledger.episodes[provider]?.affected[kind] == nil) { delays.append(due) }
            }
        }
        if let delay = delays.filter({ $0 > 0 }).min() {
            gapTimer = Timer.scheduledTimer(withTimeInterval: max(0.01, delay), repeats: false) { [weak self] _ in
                Task { @MainActor in self?.evaluateCurrent() }
            }
            gapTimer?.tolerance = 0.05
        }
    }
    private func reconcileNativeNotifications() async {
        let pending = await center.pendingNotificationRequests()
        let delivered = await center.deliveredNotifications()
        let now = Date().timeIntervalSince1970
        var changed = false
        for (request, date) in pending.map({ ($0, nil as Date?) }) + delivered.map({ ($0.request, $0.date as Date?) }) {
            let id = request.identifier
            guard id.hasPrefix("usage-limit.") || id.hasPrefix("usage-monitoring-gap/") else { continue }
            let metadata = request.content.userInfo
            let scheduledAt = metadata["scheduledAt"] as? Double
            let acquired = metadata["acquiredAt"] as? Double
            let deliveredAt = date?.timeIntervalSince1970
            if ledger.intents[id] != nil || ledger.nativeSeen[id] == nil || (deliveredAt != nil && ledger.delivery[id] == nil) {
                report?("notification-native-state", "\(id) acquired=\(evidence(acquired)) scheduled=\(evidence(scheduledAt)) delivered=\(evidence(deliveredAt))")
                changed = true
            }
            ledger.recordNative(id, scheduledAt: scheduledAt, deliveredAt: deliveredAt,
                                account: metadata["warningAccount"] as? String, now: now)
        }
        if changed, !ledgerError { save() }
    }

    private func evidence(_ time: Double?) -> String {
        time.map { String(format: "%.3f", $0) } ?? "unknown"
    }

    private func schedule(_ id: String, content: UNMutableNotificationContent, provider: String?, window: UsageWarningWindow? = nil) async {
        defer { inFlight.remove(id) }
        // A committed intent survives a crash between native add and the
        // final ledger save. If delivery cannot be reconciled, keep the
        // period reserved and report unknown evidence instead of re-sending.
        ledger.intents[id] = Date().timeIntervalSince1970
        if let account = window?.account { ledger.warningAccounts[id] = account }
        guard save() else { return }
        let scheduledAt = Date().timeIntervalSince1970
        content.userInfo = ["scheduledAt": scheduledAt]
        if let acquired = window?.acquired { content.userInfo["acquiredAt"] = acquired }
        if let account = window?.account { content.userInfo["warningAccount"] = account }
        do {
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            ledger.intents.removeValue(forKey: id)
            ledger.remember(id, now: scheduledAt)
            if let provider { ledger.episodes[provider]?.sent = true }
            report?("notification-scheduled", "\(id) acquired=\(evidence(window?.acquired)) scheduled=\(evidence(scheduledAt)) delivered=unknown")
            guard save() else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                await reconcileNativeNotifications()
            }
        } catch {
            ledger.intents.removeValue(forKey: id)
            ledger.warningAccounts.removeValue(forKey: id)
            save()
            report?("notification-error", "native scheduling failed")
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

#if PROVIDER_TEST
// Exercise the shipping eligibility and atomic ledger via the real built executable.
func runNotificationRules(input: URL, output: URL) throws {
    let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [String: Any]
    let cases = raw["cases"] as! [[String: Any]]
    let ledgerURL = output.deletingLastPathComponent().appendingPathComponent("rules-ledger.json")
    if let seed = raw["seed"] { try JSONSerialization.data(withJSONObject: seed).write(to: ledgerURL, options: .atomic) }
    let loaded = try UsageWarningLedger.loadRepairing(ledgerURL)
    var ledger = loaded.ledger
    var results = [[String: Any]]()
    for row in cases {
        let now = row["now"] as! Double
        let data = try JSONSerialization.data(withJSONObject: row["window"]!)
        let window = try JSONDecoder().decode(UsageWarningWindow.self, from: data)
        let id = window.warningID(now: now)
        let authorization = UNAuthorizationStatus(rawValue: (row["authorization"] as? Int) ?? 2) ?? .notDetermined
        let schedules = usageWarningAuthorized(authorization) && id != nil && !ledger.handled(window, now: now)
        if schedules, let id {
            let uniqueID = ledger.nativeID(for: id)
            ledger.remember(uniqueID, now: now)
            ledger.warningAccounts[uniqueID] = window.account
            try ledger.save(ledgerURL)
        }
        ledger = try UsageWarningLedger.load(ledgerURL)
        results.append(["case": row["case"]!, "eligible": id != nil, "schedules": schedules])
    }
    if let aside = loaded.repairedTo, !results.isEmpty { results[0]["repaired"] = aside.lastPathComponent }
    try JSONSerialization.data(withJSONObject: results, options: .prettyPrinted).write(to: output, options: .atomic)
}
#endif

#if PROVIDER_TEST
func runMonitoringRules(input: URL, output: URL) throws {
    let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [String: Any]
    let ledgerURL = output.deletingLastPathComponent().appendingPathComponent("monitoring-ledger.json")
    if let seed = raw["seed"] { try JSONSerialization.data(withJSONObject: seed).write(to: ledgerURL, options: .atomic) }
    let loaded = try UsageWarningLedger.loadRepairing(ledgerURL)
    var ledger = loaded.ledger
    var results = [[String: Any]]()
    for row in raw["cases"] as! [[String: Any]] {
        let now = row["now"] as! Double
        let windows = try JSONDecoder().decode([UsageWarningWindow].self, from: JSONSerialization.data(withJSONObject: row["windows"] ?? []))
        ledger.observe(windows, now: now)
        var scheduled = [String]()
        var eligibleKinds = [String: [String]]()
        for provider in UsageWarningWindow.resolvedProviders(windows) {
            let eligible = ledger.eligible(provider, now: now, activeAge: row["active_age"] as? Double)
            eligibleKinds[provider] = eligible.keys.sorted()
            let prepared = ledger.prepare(provider, eligible: eligible)
            if row["authorized"] as? Bool == true, let id = prepared {
                try ledger.save(ledgerURL)
                ledger.episodes[provider]?.sent = true
                ledger.remember(id, now: now)
                scheduled.append(id)
            }
        }
        try ledger.save(ledgerURL)
        ledger = try UsageWarningLedger.load(ledgerURL)
        results.append(["case": row["case"]!, "eligible": eligibleKinds, "scheduled": scheduled, "ledger": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ledger))])
    }
    if let aside = loaded.repairedTo, !results.isEmpty { results[0]["repaired"] = aside.lastPathComponent }
    try JSONSerialization.data(withJSONObject: results, options: .prettyPrinted).write(to: output, options: .atomic)
}
#endif
