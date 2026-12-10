import AppKit
import Darwin
import Foundation
import Security

// Shared by the UI and the nested launcher: session identity, process identity, the state
// files they exchange, advisory locks and the launcher's process scan.

struct AuditSessionKey: Codable, Equatable {
    let bootSessionUUID: String
    let securitySessionID: UInt32
    let uid: UInt32

    static func current() -> AuditSessionKey? {
        var sessionID: SecuritySessionId = noSecuritySession
        guard SessionGetInfo(callerSecuritySession, &sessionID, nil) == errSecSuccess,
              sessionID != noSecuritySession, sessionID != callerSecuritySession else { return nil }
        var bytes = [CChar](repeating: 0, count: 128)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0 else { return nil }
        let boot = String(cString: bytes)
        guard UUID(uuidString: boot) != nil else { return nil }
        return AuditSessionKey(bootSessionUUID: boot.uppercased(), securitySessionID: UInt32(sessionID), uid: UInt32(getuid()))
    }
}

struct ProcessIdentity: Codable, Equatable, Hashable, Comparable {
    let provider: String
    let pid: Int32
    let executablePath: String
    let bundleIdentifier: String?
    let startSeconds: Int64
    let startMicroseconds: Int64

    var startTime: TimeInterval {
        TimeInterval(startSeconds) + TimeInterval(startMicroseconds) / 1_000_000
    }

    static func < (lhs: ProcessIdentity, rhs: ProcessIdentity) -> Bool {
        if lhs.provider != rhs.provider { return lhs.provider < rhs.provider }
        if lhs.pid != rhs.pid { return lhs.pid < rhs.pid }
        if lhs.startSeconds != rhs.startSeconds { return lhs.startSeconds < rhs.startSeconds }
        if lhs.startMicroseconds != rhs.startMicroseconds { return lhs.startMicroseconds < rhs.startMicroseconds }
        return lhs.executablePath < rhs.executablePath
    }

    static func read(pid: pid_t, provider: String, bundleIdentifier: String?, known: proc_bsdinfo? = nil) -> ProcessIdentity? {
        guard pid > 0, let info = known ?? bsdInfo(pid), info.pbi_uid == getuid() else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return ProcessIdentity(
            provider: provider,
            pid: pid,
            executablePath: URL(fileURLWithPath: String(cString: path)).standardizedFileURL.path,
            bundleIdentifier: bundleIdentifier,
            startSeconds: Int64(info.pbi_start_tvsec),
            startMicroseconds: Int64(info.pbi_start_tvusec)
        )
    }

    static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let needed = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, needed) == needed ? info : nil
    }

    func isRunning() -> Bool {
        guard let current = Self.read(pid: pid, provider: provider, bundleIdentifier: bundleIdentifier) else { return false }
        return current.startSeconds == startSeconds
            && current.startMicroseconds == startMicroseconds
            && current.executablePath == executablePath
    }
}

struct QuitIntent: Codable, Equatable {
    let instanceID: String
    let at: TimeInterval
    let baselineIdentities: [ProcessIdentity]
}

struct UIInstanceRecord: Codable, Equatable {
    let schemaVersion: Int
    let session: AuditSessionKey
    let instanceID: String
    let process: ProcessIdentity
    let createdAt: TimeInterval
    let launchMode: String
    let launchToken: String?
    var observedGeneration: Int
    var activeIdentities: [ProcessIdentity]
    var quitIntent: QuitIntent?

    /// The launcher hands every UI it starts a token in USAGETOUCHBAR_LAUNCH_TOKEN; a UI opened
    /// by hand (Finder, Spotlight, `open`) never has one. The token is kept even when it no longer
    /// matches the launcher's pending request, so a UI that came up after the request timed out
    /// still counts as launcher-started.
    static func launchMode(token: String?) -> (mode: String, token: String?) {
        guard let token, !token.isEmpty else { return ("manual", nil) }
        return ("launcher", token)
    }
}

struct LaunchRequest: Codable, Equatable {
    let token: String
    let requestedAt: TimeInterval
    let reason: String
}

struct QuitSuppression: Codable, Equatable {
    let instanceID: String
    let at: TimeInterval
    let baselineIdentities: [ProcessIdentity]
}

struct QuitIntentAcknowledgement: Codable, Equatable {
    let instanceID: String
    let at: TimeInterval
}

struct LifecycleState: Codable, Equatable {
    let schemaVersion: Int
    let session: AuditSessionKey
    var generation: Int
    var updatedAt: TimeInterval
    var sessionActive: Bool
    var identities: [ProcessIdentity]
    var activeProviders: [String]
    var uiInstanceID: String?
    var uiProcess: ProcessIdentity?
    var uiStartedAt: TimeInterval?
    var intentionalQuit: QuitSuppression?
    var acknowledgedQuitIntent: QuitIntentAcknowledgement?
    var launchRequest: LaunchRequest?
    var lastUILaunchAt: TimeInterval?
    var recoveryAttempts: [TimeInterval]
    var exhaustedAt: TimeInterval?

    static func fresh(session: AuditSessionKey) -> LifecycleState {
        LifecycleState(
            schemaVersion: 1,
            session: session,
            generation: 0,
            updatedAt: Date().timeIntervalSince1970,
            sessionActive: true,
            identities: [],
            activeProviders: [],
            uiInstanceID: nil,
            uiProcess: nil,
            uiStartedAt: nil,
            intentionalQuit: nil,
            acknowledgedQuitIntent: nil,
            launchRequest: nil,
            lastUILaunchAt: nil,
            recoveryAttempts: [],
            exhaustedAt: nil
        )
    }

    var budget: RecoveryBudget {
        get { RecoveryBudget(attempts: recoveryAttempts, exhaustedAt: exhaustedAt) }
        set { recoveryAttempts = newValue.attempts; exhaustedAt = newValue.exhaustedAt }
    }

    /// Takes a newly seen UI instance as the current one and returns the log event. Only a UI
    /// opened by hand resets the crash budget; a UI the launcher started keeps it, including one
    /// that came up after its 20 s request timed out (a slow start that then crashes must still
    /// use up the budget instead of resetting it on every launch).
    mutating func adopt(_ record: UIInstanceRecord) -> String {
        let pending = launchRequest?.token
        uiInstanceID = record.instanceID
        uiProcess = record.process
        uiStartedAt = record.createdAt
        lastUILaunchAt = record.createdAt
        launchRequest = nil
        if record.launchMode != "manual", record.launchToken != nil, record.launchToken == pending { return "ui-adopted" }
        intentionalQuit = nil
        if record.launchMode != "manual" { return "ui-adopted-late" }
        _ = budget.reset()
        return "manual-ui-launch"
    }

    /// Only provider-set, Quit, launch, session and recovery changes are worth a write. The
    /// identity list alone churns with every CLI helper start; it stays in memory and rides
    /// along with the next real commit.
    static func needsCommit(_ before: LifecycleState, _ after: LifecycleState) -> Bool {
        var comparable = after
        comparable.identities = before.identities
        return comparable != before
    }
}

/// The UI crash budget. Every launch the launcher makes for recovery, and every launch that
/// fails or times out, is an attempt. Three attempts without a stable UI in between exhaust
/// it, and an exhausted launcher starts nothing until something resets it: a UI that stays up
/// 60 s, a launcher start, a manual launch, a released Quit, or a provider process started at
/// least 10 minutes after the exhaustion.
struct RecoveryBudget: Equatable {
    static let maxAttempts = 3
    static let stableUI: TimeInterval = 60
    static let cooldown: TimeInterval = 600

    var attempts: [TimeInterval]
    var exhaustedAt: TimeInterval?

    var canLaunch: Bool { exhaustedAt == nil && attempts.count < Self.maxAttempts }
    var isClear: Bool { attempts.isEmpty && exhaustedAt == nil }

    mutating func noteAttempt(at now: TimeInterval) { attempts.append(now) }

    /// Marks the budget exhausted once its tries are spent; true when this call did it.
    mutating func exhaustIfSpent(at now: TimeInterval) -> Bool {
        guard exhaustedAt == nil, attempts.count >= Self.maxAttempts else { return false }
        exhaustedAt = now
        return true
    }

    /// True when it cleared anything.
    mutating func reset() -> Bool {
        guard !isClear else { return false }
        attempts.removeAll()
        exhaustedAt = nil
        return true
    }

    mutating func uiStable(startedAt: TimeInterval?, running: Bool, now: TimeInterval) -> Bool {
        guard running, let startedAt, now - startedAt >= Self.stableUI else { return false }
        return reset()
    }

    mutating func newWork(identityStarts: [TimeInterval], now: TimeInterval) -> Bool {
        guard let exhaustedAt, identityStarts.contains(where: { $0 >= exhaustedAt + Self.cooldown }) else { return false }
        return reset()
    }
}

enum LifecycleNotification {
    static let stateChanged = Notification.Name("local.agents.usagetouchbar.lifecycle.state")
    static let uiChanged = Notification.Name("local.agents.usagetouchbar.lifecycle.ui")
    #if PROVIDER_TEST
    static let testQuit = Notification.Name("local.agents.usagetouchbar.lifecycle.test.quit")
    #endif

    static func post(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
    }
}

enum LifecycleEnvironment {
    // Production paths are fixed; only verification builds read overrides from the environment.
    static var stateRoot: URL {
        #if PROVIDER_TEST
        // Launcher runs set USAGETOUCHBAR_STATE_ROOT; UI-only verifiers keep using their USAGE_TEST_STATE folder.
        let environment = ProcessInfo.processInfo.environment
        guard let value = environment["USAGETOUCHBAR_STATE_ROOT"] ?? environment["USAGE_TEST_STATE"], value.hasPrefix("/") else {
            fatalError("USAGETOUCHBAR_STATE_ROOT must be an absolute path in verification builds")
        }
        return URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
        #else
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/UsageTouchBar", isDirectory: true)
        #endif
    }

    static var logRoot: URL {
        #if PROVIDER_TEST
        return stateRoot.appendingPathComponent("logs", isDirectory: true)
        #else
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Logs/UsageTouchBar", isDirectory: true)
        #endif
    }

    static var ignoredPIDs: Set<pid_t> {
        #if PROVIDER_TEST
        guard let raw = ProcessInfo.processInfo.environment["USAGETOUCHBAR_TEST_IGNORED_PIDS"] else { return [] }
        return Set(raw.split(separator: ",").compactMap { pid_t($0) })
        #else
        return []
        #endif
    }

    // Verification builds can name one extra desktop bundle that counts as Codex, so the
    // desktop (KVO) path is testable without opening a real provider app.
    static var testDesktopBundle: String? {
        #if PROVIDER_TEST
        return ProcessInfo.processInfo.environment["USAGETOUCHBAR_TEST_DESKTOP_BUNDLE"]
        #else
        return nil
        #endif
    }
}

enum LifecyclePaths {
    static var state: URL { LifecycleEnvironment.stateRoot.appendingPathComponent("state.json") }
    static var ui: URL { LifecycleEnvironment.stateRoot.appendingPathComponent("ui-instance.json") }
    static var uiLock: URL { LifecycleEnvironment.stateRoot.appendingPathComponent("ui-instance.lock") }
    static var launcherLock: URL { LifecycleEnvironment.stateRoot.appendingPathComponent("launcher.lock") }
    static var launcherLog: URL { LifecycleEnvironment.logRoot.appendingPathComponent("launcher.jsonl") }
}

final class AdvisoryFileLock {
    private let descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }

    static func acquire(_ url: URL) throws -> AdvisoryFileLock? {
        try LifecycleFiles.ensureDirectories()
        let fd = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK || code == EAGAIN { return nil }
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        _ = fchmod(fd, S_IRUSR | S_IWUSR)
        return AdvisoryFileLock(fd)
    }

    deinit {
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }
}

enum LifecycleFiles {
    static func ensureDirectories() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: LifecycleEnvironment.stateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: LifecycleEnvironment.logRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(LifecycleEnvironment.stateRoot.path, 0o700)
        _ = chmod(LifecycleEnvironment.logRoot.path, 0o700)
    }

    static func atomicWrite(_ data: Data, to destination: URL) throws {
        try ensureDirectories()
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var failure: Int32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var offset = 0
            while offset < raw.count {
                let result = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if result < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    break
                }
                offset += result
            }
        }
        if failure == 0 && fsync(fd) != 0 { failure = errno }
        _ = close(fd)
        guard failure == 0 else {
            _ = unlink(temporary.path)
            throw POSIXError(.init(rawValue: failure) ?? .EIO)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            let code = errno
            _ = unlink(temporary.path)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        _ = chmod(destination.path, S_IRUSR | S_IWUSR)
        let directoryFD = open(destination.deletingLastPathComponent().path, O_RDONLY)
        if directoryFD >= 0 { _ = fsync(directoryFD); _ = close(directoryFD) }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    static func readState(for session: AuditSessionKey) -> LifecycleState? {
        guard let state = try? decode(LifecycleState.self, from: LifecyclePaths.state),
              state.schemaVersion == 1, state.session == session else { return nil }
        return state
    }

    static func readUI(for session: AuditSessionKey) -> UIInstanceRecord? {
        guard let record = try? decode(UIInstanceRecord.self, from: LifecyclePaths.ui),
              record.schemaVersion == 1, record.session == session else { return nil }
        return record
    }

    static func writeState(_ state: LifecycleState) throws {
        try atomicWrite(encode(state), to: LifecyclePaths.state)
    }

    static func writeUI(_ record: UIInstanceRecord) throws {
        try atomicWrite(encode(record), to: LifecyclePaths.ui)
    }

    static var launcherLogLimit: Int {
        #if PROVIDER_TEST
        if let raw = ProcessInfo.processInfo.environment["USAGETOUCHBAR_TEST_LOG_MAX_BYTES"], let value = Int(raw), value > 0 { return value }
        #endif
        return 512 * 1024
    }

    // A diagnostic log: one appended line per row, no fsync (the state file keeps its own).
    // Above the size limit the file moves to launcher.jsonl.1, replacing the older copy.
    static func appendLauncherLog(event: String, generation: Int, providers: [String], detail: String = "") {
        let row: [String: Any] = ["time": Date().timeIntervalSince1970, "event": event, "generation": generation,
                                  "providers": providers.sorted(), "detail": String(detail.prefix(160))]
        guard var line = try? JSONSerialization.data(withJSONObject: row) else { return }
        line.append(0x0A)
        let path = LifecyclePaths.launcherLog.path
        var info = stat()
        if lstat(path, &info) == 0, info.st_size > 0, !endsWithNewline(path) {
            // A tail left by a failed cut or a killed launcher (or one that cannot be read back)
            // is closed with a newline first, so the next row starts on its own line.
            line.insert(0x0A, at: 0)
        }
        // A log that cannot rotate stops growing: the row is dropped rather than the cap broken.
        if info.st_size > 0, Int(info.st_size) + line.count > launcherLogLimit {
            guard rename(path, path + ".1") == 0 else { return }
            if line.first == 0x0A { line.removeFirst() }
        }
        // O_NOFOLLOW: a symlink planted at the log path is never written through.
        // O_NONBLOCK: a named pipe planted at the path cannot stall the launcher; only a regular
        // file is written (checked below).
        let flags = O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK
        var fd = open(path, flags, S_IRUSR | S_IWUSR)
        if fd < 0, errno == ENOENT, (try? ensureDirectories()) != nil {
            fd = open(path, flags, S_IRUSR | S_IWUSR)
        }
        guard fd >= 0 else { return }
        defer { _ = close(fd) }
        // Only the launcher writes this log (it holds the launcher lock), so a row that fails
        // part-way is cut back to the last complete line.
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else { return }
        let complete = line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 { if errno == EINTR { continue }; return false }
                offset += written
            }
            return true
        }
        if !complete { _ = ftruncate(fd, opened.st_size) }
    }

    private static func endsWithNewline(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        var info = stat()
        var last: UInt8 = 0
        return fstat(fd, &info) == 0 && info.st_size > 0 && pread(fd, &last, 1, info.st_size - 1) == 1 && last == 0x0A
    }
}

/// argv[0] names by process, keyed by (pid, start time, exec version), so each process image
/// costs one argument read. A reused pid has a new start time; an exec keeps the pid, the start
/// time and often the executable name (a multicall binary such as `claude` running `ugrep`), but
/// the kernel gives every exec a new pid version. A process without a readable version, and a
/// failed read, are never kept.
struct LaunchNameCache {
    private var entries: [pid_t: (start: UInt64, version: Int32, name: String)] = [:]

    var count: Int { entries.count }

    mutating func name(pid: pid_t, start: UInt64, version: Int32?, lookup: (pid_t) -> String?) -> String? {
        if let version, let entry = entries[pid], entry.start == start, entry.version == version { return entry.name }
        let name = lookup(pid)
        if let version, let name { entries[pid] = (start, version, name) } else { entries[pid] = nil }
        return name
    }

    mutating func prune(keeping listed: Set<pid_t>) {
        entries = entries.filter { listed.contains($0.key) }
    }
}

final class ProcessScanner {
    private var names = LaunchNameCache()
    private let desktopProviders: [String: String] = {
        var map = [
            "com.anthropic.claudefordesktop": "claude",
            "com.openai.codex": "codex",
            "com.openai.chat": "codex",
        ]
        if let bundle = LifecycleEnvironment.testDesktopBundle { map[bundle] = "codex" }
        return map
    }()
    private let cliNames: Set<String> = ["claude", "codex", "grok"]

    // Desktop apps by bundle id; CLIs by the name they were started under (argv[0]), the same
    // signal `ps -o comm` gives. The executable path alone is not enough: Claude Code runs helpers
    // such as `ugrep` from the `claude` binary, and counting those would undo Quit. A CLI process
    // that a provider desktop app started itself (its own Claude Code sessions, ChatGPT's codex
    // app-servers) is that app's work, already counted by the app, never new work (D28).
    func scan() throws -> [ProcessIdentity] {
        let ignored = LifecycleEnvironment.ignoredPIDs
        var identities: [pid_t: ProcessIdentity] = [:]
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard !ignored.contains(pid), let bundle = app.bundleIdentifier,
                  let provider = desktopProviders[bundle],
                  let identity = ProcessIdentity.read(pid: pid, provider: provider, bundleIdentifier: bundle) else { continue }
            identities[pid] = identity
        }
        let desktopPIDs = Set(identities.keys)
        let listed = try processIDs()
        let user = getuid()
        for pid in listed where !ignored.contains(pid) && identities[pid] == nil {
            // Another user's process can never become an identity, so it costs no argument read.
            guard let info = ProcessIdentity.bsdInfo(pid), info.pbi_uid == user else { continue }
            guard let name = cachedLaunchName(pid: pid, info: info), cliNames.contains(name),
                  !Self.descends(pid, fromAnyOf: desktopPIDs),
                  let identity = ProcessIdentity.read(pid: pid, provider: name, bundleIdentifier: nil, known: info) else { continue }
            identities[pid] = identity
        }
        names.prune(keeping: Set(listed))
        return identities.values.sorted()
    }

    /// argv[0] for one process through the cache (the scan's own path; tests call it directly).
    func cachedLaunchName(pid: pid_t, info: proc_bsdinfo) -> String? {
        let start = UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
        return names.name(pid: pid, start: start, version: Self.execVersion(pid), lookup: Self.launchName)
    }

    // proc_uniqidentifierinfo (PROC_PIDUNIQIDENTIFIERINFO, 17) from XNU's proc_info_private.h:
    // p_idversion is bumped on every exec (audit tokens rely on it), unlike pid and start time.
    private struct UniqueIdentifierInfo {
        var uuid: (UInt64, UInt64) = (0, 0)
        var uniqueID: UInt64 = 0
        var parentUniqueID: UInt64 = 0
        var idVersion: Int32 = 0
        var originalParentIDVersion: Int32 = 0
        var reserved: (UInt64, UInt64) = (0, 0)
    }

    static func execVersion(_ pid: pid_t) -> Int32? {
        var info = UniqueIdentifierInfo()
        let size = Int32(MemoryLayout<UniqueIdentifierInfo>.size)
        guard proc_pidinfo(pid, 17, 0, &info, size) == size else { return nil }
        return info.idVersion
    }

    static func descends(_ pid: pid_t, fromAnyOf ancestors: Set<pid_t>) -> Bool {
        guard !ancestors.isEmpty else { return false }
        var current = pid
        for _ in 0..<64 {
            guard let info = ProcessIdentity.bsdInfo(current) else { return false }
            let parent = pid_t(info.pbi_ppid)
            if ancestors.contains(parent) { return true }
            if parent <= 1 || parent == current { return false }
            current = parent
        }
        return false
    }

    // Lowercased basename of argv[0] from KERN_PROCARGS2 (argc, exec path, padding, argv...).
    static func launchName(_ pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var index = MemoryLayout<Int32>.size
        while index < size && buffer[index] != 0 { index += 1 }   // exec path
        while index < size && buffer[index] == 0 { index += 1 }   // padding
        let start = index
        while index < size && buffer[index] != 0 { index += 1 }
        guard index > start, let argv0 = String(bytes: buffer[start..<index], encoding: .utf8) else { return nil }
        return URL(fileURLWithPath: argv0).lastPathComponent.lowercased()
    }

    private func processIDs() throws -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return Array(pids.prefix(min(Int(count), pids.count))).filter { $0 > 0 }
    }
}

final class UIRuntime {
    let session: AuditSessionKey
    let lock: AdvisoryFileLock
    let instanceID: String
    let process: ProcessIdentity
    private(set) var record: UIInstanceRecord

    private init(session: AuditSessionKey, lock: AdvisoryFileLock, record: UIInstanceRecord) {
        self.session = session
        self.lock = lock
        self.instanceID = record.instanceID
        self.process = record.process
        self.record = record
    }

    /// Takes the single-UI lock before anything else; nil means another UI already owns it.
    static func start() throws -> UIRuntime? {
        guard let session = AuditSessionKey.current() else { throw RuntimeFailure.invalidSession }
        guard let lock = try AdvisoryFileLock.acquire(LifecyclePaths.uiLock) else { return nil }
        guard let process = ProcessIdentity.read(pid: getpid(), provider: "usage-touchbar", bundleIdentifier: Bundle.main.bundleIdentifier) else {
            throw RuntimeFailure.processIdentityUnavailable
        }
        let state = LifecycleFiles.readState(for: session)
        let token = ProcessInfo.processInfo.environment["USAGETOUCHBAR_LAUNCH_TOKEN"]
        let launch = UIInstanceRecord.launchMode(token: token)
        let record = UIInstanceRecord(
            schemaVersion: 1,
            session: session,
            instanceID: UUID().uuidString,
            process: process,
            createdAt: Date().timeIntervalSince1970,
            launchMode: launch.mode,
            launchToken: launch.token,
            observedGeneration: state?.generation ?? 0,
            activeIdentities: state?.identities ?? [],
            quitIntent: nil
        )
        try LifecycleFiles.writeUI(record)
        LifecycleNotification.post(LifecycleNotification.uiChanged)
        return UIRuntime(session: session, lock: lock, record: record)
    }

    func consume(_ state: LifecycleState) {
        // Identity-only churn never reaches the state file, so a new generation is the only
        // reason to rewrite the record; the identity list is refreshed with it.
        guard state.session == session, record.observedGeneration != state.generation else { return }
        record.observedGeneration = state.generation
        record.activeIdentities = state.identities.sorted()
        try? LifecycleFiles.writeUI(record)
        LifecycleNotification.post(LifecycleNotification.uiChanged)
    }

    func recordQuit() throws {
        let state = LifecycleFiles.readState(for: session)
        if let state { record.activeIdentities = state.identities.sorted(); record.observedGeneration = state.generation }
        // Keep the intent out of memory unless it reached disk: a cancelled Quit must not be
        // published later by consume().
        var updated = record
        updated.quitIntent = QuitIntent(instanceID: instanceID, at: Date().timeIntervalSince1970, baselineIdentities: updated.activeIdentities)
        try LifecycleFiles.writeUI(updated)
        record = updated
        LifecycleNotification.post(LifecycleNotification.uiChanged)
    }
}

enum RuntimeFailure: Error {
    case invalidSession
    case processIdentityUnavailable
}
