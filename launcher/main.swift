import AppKit
import Darwin
import Foundation

// The launcher lives at UsageTouchBar.app/Contents/Library/LoginItems/UsageTouchBarLauncher.app.
// It alone detects provider work, starts the UI through LaunchServices, honours Quit and bounds
// crash recovery; the UI consumes its state file.
private let uiBundleURL: URL = Bundle.main.bundleURL
    .deletingLastPathComponent()   // LoginItems
    .deletingLastPathComponent()   // Library
    .deletingLastPathComponent()   // Contents
    .deletingLastPathComponent()   // the UI .app

@MainActor
final class LifecycleLauncher: NSObject, NSApplicationDelegate {
    private let session: AuditSessionKey
    private let timer: DispatchSourceTimer
    private let workspace = NSWorkspace.shared
    private let scanner = ProcessScanner()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var applicationsObservation: NSKeyValueObservation?
    private var instanceLock: AdvisoryFileLock?
    private var state: LifecycleState
    private var started = false
    // Set when a commit could not reach state.json; the next reconcile writes again even if
    // only identities changed, so the UI never stays on a state it was not given.
    private var unwritten = false

    init(session: AuditSessionKey, state: LifecycleState, lock: AdvisoryFileLock) {
        self.session = session
        self.state = state
        self.instanceLock = lock
        self.timer = DispatchSource.makeTimerSource(queue: .main)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !started else { return }
        started = true
        // A launcher start (login, install, launchctl) is deliberate, not a UI crash: the crash
        // budget starts over, while a recorded Quit still holds.
        if state.budget.reset() {
            LifecycleFiles.appendLauncherLog(event: "recovery-budget-reset", generation: state.generation, providers: state.activeProviders, detail: "launcher-start")
        }
        do {
            try LifecycleFiles.ensureDirectories()
            try LifecycleFiles.writeState(state)
        } catch {
            LifecycleFiles.appendLauncherLog(event: "state-start-failed", generation: state.generation, providers: [], detail: String(describing: error))
            NSApp.terminate(nil)
            return
        }
        observeWorkspace()
        timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in Task { @MainActor in self?.scanAndReconcile() } }
        timer.resume()
        LifecycleFiles.appendLauncherLog(event: "launcher-start", generation: state.generation, providers: state.activeProviders)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer.cancel()
        for observer in workspaceObservers { workspace.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        applicationsObservation = nil
    }

    private func observeWorkspace() {
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didWakeNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.willPowerOffNotification] {
            workspaceObservers.append(workspace.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let reason = note.name == NSWorkspace.didWakeNotification ? "wake" : "workspace-change"
                Task { @MainActor in self?.handleWorkspace(noteName: note.name, reason: reason) }
            })
        }
        applicationsObservation = workspace.observe(\.runningApplications, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.requestScan(reason: "running-applications-change") }
        }
    }

    private func handleWorkspace(noteName: Notification.Name, reason: String) {
        if noteName == NSWorkspace.sessionDidResignActiveNotification || noteName == NSWorkspace.willPowerOffNotification {
            if state.sessionActive {
                state.sessionActive = false
                commit(event: "session-suspended", detail: reason)
            }
            return
        }
        if noteName == NSWorkspace.sessionDidBecomeActiveNotification, !state.sessionActive {
            state.sessionActive = true
            commit(event: "session-resumed", detail: "same-session")
        }
        requestScan(reason: reason)
    }

    private func requestScan(reason: String) {
        Task { @MainActor [weak self] in self?.scanAndReconcile(reason: reason) }
    }

    private func scanAndReconcile(reason: String = "interval") {
        precondition(Thread.isMainThread)
        do {
            let identities = try scanner.scan()
            reconcile(identities: identities, reason: reason)
        } catch {
            LifecycleFiles.appendLauncherLog(event: "scan-failed", generation: state.generation, providers: state.activeProviders, detail: "native process scan unavailable")
        }
    }

    private func reconcile(identities: [ProcessIdentity], reason: String) {
        let now = Date().timeIntervalSince1970
        let before = state
        let previousIdentities = Set(state.identities)
        let currentIdentities = Set(identities)
        let newIdentities = currentIdentities.subtracting(previousIdentities)
        state.identities = identities
        state.activeProviders = Array(Set(identities.map(\.provider))).sorted()

        let uiRecord = LifecycleFiles.readUI(for: session)
        if let record = uiRecord,
           let intent = record.quitIntent,
           intent.instanceID == record.instanceID {
            let acknowledgement = QuitIntentAcknowledgement(instanceID: intent.instanceID, at: intent.at)
            if state.acknowledgedQuitIntent != acknowledgement {
                state.acknowledgedQuitIntent = acknowledgement
                if state.intentionalQuit?.instanceID != intent.instanceID || state.intentionalQuit?.at != intent.at {
                    state.intentionalQuit = QuitSuppression(instanceID: intent.instanceID, at: intent.at, baselineIdentities: intent.baselineIdentities.sorted())
                    state.uiInstanceID = intent.instanceID
                    state.uiProcess = record.process
                    state.uiStartedAt = record.createdAt
                    state.launchRequest = nil
                    LifecycleFiles.appendLauncherLog(event: "intentional-quit", generation: state.generation, providers: state.activeProviders)
                }
            }
        }

        if let suppression = state.intentionalQuit {
            let bornAfterQuit = identities.contains { $0.startTime > suppression.at }
            if bornAfterQuit {
                state.intentionalQuit = nil
                _ = state.budget.reset()
                LifecycleFiles.appendLauncherLog(event: "quit-released-new-identity", generation: state.generation, providers: state.activeProviders)
            }
        }
        // New CLI processes alone never reset the crash budget: a UI that crashes on launch
        // would otherwise relaunch every 10 s while CLIs keep starting.
        if !newIdentities.isEmpty, state.budget.newWork(identityStarts: newIdentities.map(\.startTime), now: now) {
            LifecycleFiles.appendLauncherLog(event: "recovery-budget-reset", generation: state.generation, providers: state.activeProviders, detail: "new-work-after-cooldown")
        }

        if let record = uiRecord, state.uiInstanceID != record.instanceID {
            let event = state.adopt(record)
            LifecycleFiles.appendLauncherLog(event: event, generation: state.generation, providers: state.activeProviders)
        }

        if let request = state.launchRequest, now - request.requestedAt >= 20 {
            state.launchRequest = nil
            if request.reason != "recovery" { state.budget.noteAttempt(at: now) }
            if state.budget.exhaustIfSpent(at: now) {
                LifecycleFiles.appendLauncherLog(event: "recovery-exhausted", generation: state.generation, providers: state.activeProviders)
            }
            LifecycleFiles.appendLauncherLog(event: "launch-timeout", generation: state.generation, providers: state.activeProviders, detail: request.reason)
        }

        if !state.budget.isClear, state.budget.uiStable(startedAt: state.uiStartedAt, running: state.uiProcess?.isRunning() == true, now: now) {
            LifecycleFiles.appendLauncherLog(event: "recovery-budget-reset", generation: state.generation, providers: state.activeProviders, detail: "stable-ui")
        }

        if unwritten || LifecycleState.needsCommit(before, state) { commit(event: "state-change", detail: reason) }
        evaluateLaunch(now: now)
    }

    private func evaluateLaunch(now: TimeInterval) {
        if !state.sessionActive || state.intentionalQuit != nil { return }
        if state.exhaustedAt != nil { return }
        if state.launchRequest != nil { return }
        if state.uiProcess?.isRunning() == true { return }

        let isRecovery = state.uiInstanceID != nil || !state.recoveryAttempts.isEmpty
        guard isRecovery || !state.activeProviders.isEmpty else { return }
        if let lastLaunch = state.lastUILaunchAt, now - lastLaunch < 10 { return }

        if isRecovery, !state.budget.canLaunch {
            if state.budget.exhaustIfSpent(at: now) {
                LifecycleFiles.appendLauncherLog(event: "recovery-exhausted", generation: state.generation, providers: state.activeProviders)
                commit(event: "recovery-exhausted")
            }
            return
        }
        startUI(reason: isRecovery ? "recovery" : "activity", at: now)
    }

    private func startUI(reason: String, at now: TimeInterval) {
        precondition(Thread.isMainThread)
        guard state.launchRequest == nil else { return }
        let token = UUID().uuidString
        let request = LaunchRequest(token: token, requestedAt: now, reason: reason)
        state.launchRequest = request
        state.lastUILaunchAt = now
        if reason == "recovery" { state.budget.noteAttempt(at: now) }
        commit(event: "launch-request", detail: reason)

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = false
        var environment = ["USAGETOUCHBAR_LAUNCH_TOKEN": token]
        #if PROVIDER_TEST
        // Verification builds hand their isolated roots to the UI they start.
        for (key, value) in ProcessInfo.processInfo.environment
        where key.hasPrefix("USAGETOUCHBAR_") || key.hasPrefix("USAGE_TEST_") {
            environment[key] = environment[key] ?? value
        }
        #endif
        configuration.environment = environment
        workspace.openApplication(at: uiBundleURL, configuration: configuration) { [weak self] _, error in
            guard let self else { return }
            Task { @MainActor in
                guard self.state.launchRequest?.token == token else { return }
                if error != nil {
                    let failedAt = Date().timeIntervalSince1970
                    self.state.launchRequest = nil
                    if reason != "recovery" { self.state.budget.noteAttempt(at: failedAt) }
                    if self.state.budget.exhaustIfSpent(at: failedAt) {
                        LifecycleFiles.appendLauncherLog(event: "recovery-exhausted", generation: self.state.generation, providers: self.state.activeProviders)
                    }
                    LifecycleFiles.appendLauncherLog(event: "launch-failed", generation: self.state.generation, providers: self.state.activeProviders, detail: reason)
                    self.commit(event: "launch-failed")
                }
            }
        }
    }

    private func commit(event: String, detail: String = "") {
        state.generation += 1
        state.updatedAt = Date().timeIntervalSince1970
        do {
            try LifecycleFiles.writeState(state)
            unwritten = false
            LifecycleNotification.post(LifecycleNotification.stateChanged)
            LifecycleFiles.appendLauncherLog(event: event, generation: state.generation, providers: state.activeProviders, detail: detail)
        } catch {
            unwritten = true
            LifecycleFiles.appendLauncherLog(event: "state-write-failed", generation: state.generation, providers: state.activeProviders, detail: String(describing: error))
        }
    }
}

#if PROVIDER_TEST
// Drives the launcher's pure rules (crash budget, commit rule, argv cache, log rotation) from a
// scripted input, so tests run the shipping code without a login session or a live UI.
enum LifecycleRules {
    static func guarded(_ path: String) -> URL {
        let work = ProcessInfo.processInfo.environment["USAGE_TEST_ROOT"] ?? ""
        guard work.hasPrefix("/") else { fatalError("USAGE_TEST_ROOT must be an absolute path") }
        let root = URL(fileURLWithPath: work).resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix("/") else { fatalError("Verification paths must be inside execution artifacts") }
        let url = resolved(URL(fileURLWithPath: path).standardizedFileURL)
        guard url.path.hasPrefix(root + "/") else { fatalError("Verification paths must be inside execution artifacts") }
        return url
    }

    // Foundation leaves a path untouched when its last part does not exist yet, even if a folder
    // above it is a symlink; so resolve the deepest part that exists (following dangling links)
    // and add the missing parts back.
    private static func resolved(_ url: URL, links: Int = 0) -> URL {
        let manager = FileManager.default
        if url.path == "/" || manager.fileExists(atPath: url.path) { return url.resolvingSymlinksInPath() }
        if links < 32, let target = try? manager.destinationOfSymbolicLink(atPath: url.path) {
            return resolved(URL(fileURLWithPath: target, relativeTo: url.deletingLastPathComponent()).standardizedFileURL, links: links + 1)
        }
        return resolved(url.deletingLastPathComponent(), links: links).appendingPathComponent(url.lastPathComponent)
    }

    static func run(input: URL, output: URL) throws {
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [String: Any]
        var results = [[String: Any]]()
        for scenario in raw["scenarios"] as! [[String: Any]] {
            let name = scenario["name"] as! String
            switch scenario["kind"] as! String {
            case "budget": results.append(["name": name, "steps": budget(scenario["events"] as! [[String: Any]])])
            case "commit": results.append(["name": name, "commits": commit(scenario["changes"] as! [String])])
            case "scan-cache": results.append(["name": name, "scans": scanCache(scenario["scans"] as! [[[String: Any]]])])
            case "adopt": results.append(["name": name, "cases": adopt(scenario["cases"] as! [[String: Any]])])
            case "native-names":
                results.append(["name": name, "names": nativeNames(pid: pid_t(scenario["pid"] as! Int), expect: scenario["expect"] as! Int,
                                                                   ack: guarded(scenario["ack"] as! String))])
            case "log":
                // Every path the log rows touch must resolve inside the test root, including a
                // log file or folder that is itself a symlink, before anything is created.
                for path in [LifecycleEnvironment.stateRoot.path, LifecycleEnvironment.logRoot.path,
                             LifecyclePaths.launcherLog.path, LifecyclePaths.launcherLog.path + ".1"] { _ = guarded(path) }
                let count = scenario["count"] as! Int
                for index in 0..<count {
                    LifecycleFiles.appendLauncherLog(event: "test-row", generation: index, providers: ["claude"], detail: String(repeating: "x", count: 200))
                }
                results.append(["name": name, "appended": count, "path": LifecyclePaths.launcherLog.path])
            default: throw CocoaError(.featureUnsupported)
            }
        }
        try JSONSerialization.data(withJSONObject: results, options: .prettyPrinted).write(to: output, options: .atomic)
    }

    // The same calls the launcher makes: a failed or timed-out launch notes an attempt and may
    // exhaust the budget; every tick checks for a stable UI and for new work after the cooldown.
    static func budget(_ events: [[String: Any]]) -> [[String: Any]] {
        var budget = RecoveryBudget(attempts: [], exhaustedAt: nil)
        var uiStartedAt: TimeInterval?
        var uiRunning = false
        var steps = [[String: Any]]()
        for event in events {
            let at = event["at"] as! Double
            var reset = ""
            switch event["event"] as! String {
            case "launch-failed":
                budget.noteAttempt(at: at)
                _ = budget.exhaustIfSpent(at: at)
            case "ui-up": uiStartedAt = at; uiRunning = true
            case "ui-down": uiRunning = false
            case "new-identity":
                if budget.newWork(identityStarts: [event["start"] as! Double], now: at) { reset = "new-work-after-cooldown" }
            case "launcher-start", "manual-launch":
                if budget.reset() { reset = event["event"] as! String }
            case "tick": break
            default: fatalError("unknown budget event")
            }
            if !budget.isClear, budget.uiStable(startedAt: uiStartedAt, running: uiRunning, now: at) { reset = "stable-ui" }
            steps.append(["at": at, "attempts": budget.attempts.count, "exhausted": budget.exhaustedAt != nil,
                          "canLaunch": budget.canLaunch, "reset": reset])
        }
        return steps
    }

    // Each case: the token the UI was started with (none for a manual open) and the launcher's
    // pending request token (none once the 20 s request timed out), against a spent budget.
    static func adopt(_ cases: [[String: Any]]) -> [[String: Any]] {
        let session = AuditSessionKey(bootSessionUUID: UUID().uuidString, securitySessionID: 1, uid: getuid())
        let process = ProcessIdentity(provider: "usage-touchbar", pid: 5151, executablePath: "/Applications/UsageTouchBar.app", bundleIdentifier: nil, startSeconds: 1_800_000_000, startMicroseconds: 1)
        return cases.map { item in
            var state = LifecycleState.fresh(session: session)
            for at in [1.0, 2.0, 3.0] { state.budget.noteAttempt(at: at) }
            _ = state.budget.exhaustIfSpent(at: 3)
            if let pending = item["pending"] as? String { state.launchRequest = LaunchRequest(token: pending, requestedAt: 0, reason: "recovery") }
            let launch = UIInstanceRecord.launchMode(token: item["token"] as? String)
            let record = UIInstanceRecord(schemaVersion: 1, session: session, instanceID: UUID().uuidString, process: process, createdAt: 30,
                                          launchMode: launch.mode, launchToken: launch.token, observedGeneration: 0, activeIdentities: [], quitIntent: nil)
            let event = state.adopt(record)
            return ["case": item["case"] as! String, "mode": launch.mode, "event": event, "attempts": state.budget.attempts.count,
                    "exhausted": state.exhaustedAt != nil, "pendingCleared": state.launchRequest == nil]
        }
    }

    static func commit(_ changes: [String]) -> [[String: Any]] {
        let session = AuditSessionKey(bootSessionUUID: UUID().uuidString, securitySessionID: 1, uid: getuid())
        let identity = ProcessIdentity(provider: "claude", pid: 4242, executablePath: "/usr/local/bin/claude", bundleIdentifier: nil, startSeconds: 1_800_000_000, startMicroseconds: 1)
        var before = LifecycleState.fresh(session: session)
        before.identities = [identity]
        before.activeProviders = ["claude"]
        return changes.map { change in
            var after = before
            switch change {
            case "identities":
                after.identities.append(ProcessIdentity(provider: "claude", pid: 4343, executablePath: "/usr/local/bin/claude", bundleIdentifier: nil, startSeconds: 1_800_000_100, startMicroseconds: 2))
            case "providers": after.activeProviders = ["claude", "grok"]
            case "quit": after.intentionalQuit = QuitSuppression(instanceID: "ui", at: 1_800_000_200, baselineIdentities: [identity])
            case "launch-request": after.launchRequest = LaunchRequest(token: "t", requestedAt: 1_800_000_300, reason: "activity")
            case "recovery": after.budget.noteAttempt(at: 1_800_000_400)
            case "session": after.sessionActive = false
            default: fatalError("unknown commit change")
            }
            return ["change": change, "needsCommit": LifecycleState.needsCommit(before, after)]
        }
    }

    // The scanner's real per-process path (bsdinfo, exec version, cached argv read) against a live
    // pid. Consecutive repeats are folded, so an exec shows as a new name; each new name is
    // acknowledged as file `<ack>/<count>`, which the test's child waits for before it execs again.
    // Stops at `expect` names or after 10 s.
    static func nativeNames(pid: pid_t, expect: Int, ack: URL) -> [String] {
        let scanner = ProcessScanner()
        var seen = [String]()
        let deadline = Date().addingTimeInterval(10)
        while seen.count < expect, Date() < deadline {
            if let info = ProcessIdentity.bsdInfo(pid), let name = scanner.cachedLaunchName(pid: pid, info: info), seen.last != name {
                seen.append(name)
                FileManager.default.createFile(atPath: ack.appendingPathComponent("\(seen.count)").path, contents: nil)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return seen
    }

    // Each scan is a process table of rows {pid, start, version, name}: `version` is the exec
    // version (leave it out for a process whose version cannot be read, which is never cached),
    // `name` the argv[0] a read returns (leave it out for a failed read). Reads are counted.
    static func scanCache(_ scans: [[[String: Any]]]) -> [[String: Any]] {
        var cache = LaunchNameCache()
        return scans.map { table in
            var reads = 0
            var names = [pid_t: String]()
            var listed = Set<pid_t>()
            for row in table {
                let pid = pid_t(row["pid"] as! Int)
                listed.insert(pid)
                names[pid] = row["name"] as? String
            }
            var correct = true
            for row in table {
                let pid = pid_t(row["pid"] as! Int)
                let found = cache.name(pid: pid, start: UInt64(row["start"] as! Int), version: (row["version"] as? Int).map { Int32($0) },
                                       lookup: { reads += 1; return names[$0] })
                correct = correct && found == names[pid]
            }
            cache.prune(keeping: listed)
            return ["reads": reads, "cached": cache.count, "namesMatch": correct]
        }
    }
}
#endif

@main
enum UsageTouchBarLauncherMain {
    static func main() {
        #if PROVIDER_TEST
        let args = CommandLine.arguments
        if args.count == 4 && args[1] == "--lifecycle-rules" {
            do { try LifecycleRules.run(input: LifecycleRules.guarded(args[2]), output: LifecycleRules.guarded(args[3])) }
            catch { fputs("Lifecycle rules failed\n", stderr); exit(2) }
            return
        }
        #else
        guard !CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--lifecycle-") }) else { exit(2) }
        #endif
        guard let session = AuditSessionKey.current() else { exit(78) }
        do {
            guard let lock = try AdvisoryFileLock.acquire(LifecyclePaths.launcherLock) else { exit(0) }
            let state = LifecycleFiles.readState(for: session) ?? LifecycleState.fresh(session: session)
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let launcher = LifecycleLauncher(session: session, state: state, lock: lock)
            app.delegate = launcher
            objc_setAssociatedObject(app, "launcher", launcher, .OBJC_ASSOCIATION_RETAIN)
            app.run()
        } catch {
            exit(78)
        }
    }
}
