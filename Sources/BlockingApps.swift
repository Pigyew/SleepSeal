import Foundation
import AppKit
import CoreGraphics
import IOKit.pwr_mgt
import Darwin

struct BlockingAppsInventory {
    let assertions: [BlockingSleepAssertion]
    let applications: [BlockingAppIdentity]
}

struct BlockingAppsResult {
    var candidateCount = 0
    var requestedApps: [BlockingAppIdentity] = []
    var terminatedApps: [BlockingAppIdentity] = []
    /// Original selected applications that remain alive. A save dialog may
    /// release an assertion without closing its application.
    var remainingApps: [BlockingAppIdentity] = []
    var cancelled = false
    var timedOut = false
    var error: String?
    var requestedCount: Int { requestedApps.count }
    var terminatedCount: Int { terminatedApps.count }
    var remainingCount: Int { remainingApps.count }
    var canProceedWithSleep: Bool { remainingApps.isEmpty && !cancelled && !timedOut && error == nil }
}

enum BlockingQuitAttempt: Equatable {
    case requested, refused, stale, noLongerBlocking, cancelled, timedOut
    case unavailable(String)
}

enum BlockingProcessPresence { case original, gone, unknown }

struct BlockingProcessMetadata: Equatable {
    let pid: Int32
    let uid: UInt32?
    let displayName: String
    let processName: String
    let bundleID: String?
    let bundlePath: String?
}

enum SleepBlockerRoleSnapshot: String, Equatable {
    case app
    case background
    case system
}

struct SleepBlockerSnapshot: Equatable {
    let pid: Int32
    let name: String
    let processName: String
    let bundleID: String?
    let bundlePath: String?
    let role: SleepBlockerRoleSnapshot
    let preventsSystemSleep: Bool
    let preventsDisplaySleep: Bool
    let reasons: [String]
    let durationText: String
    let rawLines: [String]
    let fallbackSymbol: String
    let quitTarget: BlockingAppIdentity?
}

/// The host boundary permits tests to simulate applications and main-queue
/// delays without querying, terminating or otherwise changing real processes.
protocol BlockingAppsHost: AnyObject {
    var currentUID: UInt32 { get }
    var ownPID: Int32 { get }
    func now() -> TimeInterval
    func isConsoleOwner() -> Bool
    func activeAssertions() throws -> [BlockingSleepAssertion]
    func application(pid: Int32) -> BlockingAppIdentity?
    func processMetadata(pid: Int32) -> BlockingProcessMetadata?
    func presence(of identity: BlockingAppIdentity) -> BlockingProcessPresence
    func normalQuit(_ identity: BlockingAppIdentity, permitted: () -> Bool) -> Bool
    func onMain(deadline: TimeInterval, cancelled: @escaping () -> Bool,
                action: @escaping (@escaping () -> Bool) -> BlockingQuitAttempt) -> BlockingQuitAttempt
    func waitBriefly(until deadline: TimeInterval)
}

extension BlockingAppsHost {
    func processMetadata(pid: Int32) -> BlockingProcessMetadata? {
        guard let app = application(pid: pid) else { return nil }
        return BlockingProcessMetadata(
            pid: pid,
            uid: app.uid,
            displayName: app.displayName,
            processName: (app.executablePath as NSString).lastPathComponent,
            bundleID: app.bundleID.isEmpty ? nil : app.bundleID,
            bundlePath: BlockingAppsPolicy.enclosingAppBundlePath(for: app.executablePath)
        )
    }
}

enum BlockingAssertionReader {
    private static func exactInteger(_ object: Any) -> Int64? {
        guard let number = object as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
        let value = number.int64Value
        guard number.doubleValue == Double(value) else { return nil }
        return value
    }

    private static func cleanText(_ raw: Any?, limit: Int = 240) -> String {
        guard let text = raw as? String else { return "" }
        let filtered = String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(limit))
        return filtered.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The public IOPM API supplies CFNumber PID keys and typed assertion
    /// dictionaries. Never derive a target PID from pmset display strings.
    static func parse(_ dictionary: NSDictionary) -> [BlockingSleepAssertion] {
        var assertions: [BlockingSleepAssertion] = []
        let systemTypes: Set<String> = [kIOPMAssertPreventUserIdleSystemSleep as String,
            kIOPMAssertionTypePreventSystemSleep as String, kIOPMAssertionTypeNoIdleSleep as String]
        let displayTypes: Set<String> = [kIOPMAssertPreventUserIdleDisplaySleep as String,
            kIOPMAssertionTypeNoDisplaySleep as String]
        for (rawPID, rawAssertions) in dictionary {
            guard let pid = exactInteger(rawPID), pid > 0, pid <= Int64(Int32.max),
                  let entries = rawAssertions as? [NSDictionary] else { continue }
            for entry in entries {
                guard let rawLevel = entry[kIOPMAssertionLevelKey as String],
                      exactInteger(rawLevel) == Int64(kIOPMAssertionLevelOn),
                      let type = entry[kIOPMAssertionTypeKey as String] as? String else { continue }
                let kind: BlockingAssertionKind
                if systemTypes.contains(type) { kind = .system }
                else if displayTypes.contains(type) { kind = .display }
                else { continue }
                let readable = cleanText(entry[kIOPMAssertionHumanReadableReasonKey as String])
                let assertionName = cleanText(entry[kIOPMAssertionNameKey as String])
                let processName = cleanText(entry["Process Name"], limit: 120)
                let startedAt = entry["AssertStartWhen"] as? Date
                assertions.append(BlockingSleepAssertion(
                    pid: Int32(pid),
                    kind: kind,
                    type: type,
                    name: readable.isEmpty ? assertionName : readable,
                    processName: processName,
                    startedAt: startedAt
                ))
            }
        }
        return assertions
    }

    static func read() throws -> [BlockingSleepAssertion] {
        var dictionary: Unmanaged<CFDictionary>?
        let result = IOPMCopyAssertionsByProcess(&dictionary)
        guard result == kIOReturnSuccess, let dictionary else {
            throw BlockingAppsFailure("Cannot read active power assertions / 无法读取当前电源断言 (\(result))")
        }
        return parse(dictionary.takeRetainedValue() as NSDictionary)
    }
}

struct BlockingAppsFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum BlockingApps {
    /// Manual sleep must account for every eligible blocker, including apps
    /// discovered after a completed batch. All batches and the final complete
    /// inventory share the caller's original deadline.
    static func prepareForManualSleep(deadline: TimeInterval,
        cancelled: @escaping () -> Bool) -> BlockingAppsResult {
        guard !Thread.isMainThread else {
            return BlockingAppsResult(error: "Quit preparation must run off the UI thread / 退出准备需要在后台运行")
        }
        return prepareForManualSleep(host: NativeBlockingAppsHost(), deadline: deadline, cancelled: cancelled)
    }

    static func prepareForManualSleep(host: BlockingAppsHost, deadline: TimeInterval,
        cancelled: @escaping () -> Bool) -> BlockingAppsResult {
        var result = BlockingAppsResult()
        var candidates: [BlockingAppIdentity] = []
        var processed: [BlockingAppIdentity] = []

        func appendUnique(_ values: [BlockingAppIdentity], to identities: inout [BlockingAppIdentity]) {
            for value in values where !identities.contains(where: { BlockingAppsPolicy.sameProcess($0, value) }) {
                identities.append(value)
            }
        }
        func finish() -> BlockingAppsResult {
            result.candidateCount = candidates.count
            result.terminatedApps = result.requestedApps.filter { host.presence(of: $0) == .gone }
            // Releasing an assertion during a save prompt is not an exit.
            result.remainingApps = candidates.filter { host.presence(of: $0) != .gone }
            result.cancelled = result.cancelled || cancelled()
            result.timedOut = result.timedOut || (!result.cancelled && (!deadline.isFinite || host.now() >= deadline))
            return result
        }

        while true {
            if cancelled() { result.cancelled = true; return finish() }
            guard deadline.isFinite, host.now() < deadline else { result.timedOut = true; return finish() }
            let current: BlockingAppsInventory
            do { current = try inventory(host: host, deadline: deadline, cancelled: cancelled) }
            catch { result.error = String(describing: error); return finish() }
            appendUnique(current.applications, to: &candidates)
            // inventory may have stopped partway through its PID list. Never
            // interpret that partial or cancelled scan as clearance to sleep.
            if cancelled() { result.cancelled = true; return finish() }
            guard host.now() < deadline else { result.timedOut = true; return finish() }
            guard !current.applications.isEmpty else { return finish() }

            let next = Array(current.applications.filter { app in
                !processed.contains { BlockingAppsPolicy.sameProcess($0, app) }
            }.prefix(BlockingAppsCoordinator.maximumBatchSize))
            // An already attempted app still blocking sleep must not receive
            // repeated quit/save prompts during this explicit request.
            guard !next.isEmpty else { return finish() }
            appendUnique(next, to: &processed)
            let batch = requestQuitBlockingApps(host: host, applications: next,
                deadline: deadline, cancelled: cancelled)
            appendUnique(batch.requestedApps, to: &result.requestedApps)
            result.cancelled = batch.cancelled
            result.timedOut = batch.timedOut
            result.error = batch.error
            if !batch.canProceedWithSleep { return finish() }
            // Loop through a fresh full inventory even if the previous batch
            // exited completely; its result only covers that batch's identities.
        }
    }

    static func inventory(deadline: TimeInterval? = nil, cancelled: () -> Bool = { false },
                          allowAccessoryApps: Bool = false) throws -> BlockingAppsInventory {
        try inventory(host: NativeBlockingAppsHost(), deadline: deadline, cancelled: cancelled,
                      allowAccessoryApps: allowAccessoryApps)
    }

    static func inventory(host: BlockingAppsHost, deadline: TimeInterval? = nil,
                          cancelled: () -> Bool = { false }, matching: [BlockingAppIdentity]? = nil,
                          allowAccessoryApps: Bool = false) throws -> BlockingAppsInventory {
        guard host.isConsoleOwner() else { throw BlockingAppsFailure("This account is not the active console / 此账户不是当前控制台用户") }
        if cancelled() || deadline.map({ host.now() >= $0 }) == true {
            return BlockingAppsInventory(assertions: [], applications: [])
        }
        let assertions = try host.activeAssertions()
        let matchingPIDs = matching.map { Set($0.map(\.pid)) }
        var applications: [BlockingAppIdentity] = []
        for pid in Set(assertions.map(\.pid)).sorted() {
            if cancelled() || deadline.map({ host.now() >= $0 }) == true { break }
            if let matchingPIDs, !matchingPIDs.contains(pid) { continue }
            if let app = host.application(pid: pid) { applications.append(app) }
        }
        return BlockingAppsInventory(assertions: assertions,
            applications: BlockingAppsPolicy.select(assertions: assertions, applications: applications,
                currentUID: host.currentUID, ownPID: host.ownPID, allowAccessoryApps: allowAccessoryApps))
    }

    /// Call on the serialized background coordinator, never the UI thread.
    /// `cancelled` must be thread-safe because it is also checked immediately
    /// before the main-thread normal quit. `shouldRequest` runs only on the
    /// caller's serial queue and can claim the coordinator's attempt ledger.
    static func requestQuitBlockingApps(applications: [BlockingAppIdentity]? = nil,
        deadline: TimeInterval, cancelled: @escaping () -> Bool,
        shouldRequest: ((BlockingAppIdentity) -> Bool)? = nil,
        allowAccessoryApps: Bool = false) -> BlockingAppsResult {
        guard !Thread.isMainThread else {
            return BlockingAppsResult(error: "Quit preparation must run off the UI thread / 退出准备需要在后台运行")
        }
        return requestQuitBlockingApps(host: NativeBlockingAppsHost(), applications: applications,
            deadline: deadline, cancelled: cancelled, shouldRequest: shouldRequest,
            allowAccessoryApps: allowAccessoryApps)
    }

    static func requestQuitBlockingApps(host: BlockingAppsHost, applications: [BlockingAppIdentity]? = nil,
        deadline: TimeInterval, cancelled: @escaping () -> Bool,
        shouldRequest: ((BlockingAppIdentity) -> Bool)? = nil,
        allowAccessoryApps: Bool = false) -> BlockingAppsResult {
        var result = BlockingAppsResult()
        guard !cancelled() else { result.cancelled = true; return result }
        guard deadline.isFinite, host.now() < deadline else { result.timedOut = true; return result }
        let selected: [BlockingAppIdentity]
        do {
            let current = try inventory(host: host, deadline: deadline, cancelled: cancelled,
                                        matching: applications, allowAccessoryApps: allowAccessoryApps)
            selected = current.applications.filter { current in
                applications == nil || applications!.contains { BlockingAppsPolicy.sameProcess($0, current) }
            }
        } catch { result.error = String(describing: error); return result }
        result.candidateCount = selected.count
        result.remainingApps = selected
        for expected in selected {
            if cancelled() { result.cancelled = true; break }
            if host.now() >= deadline { result.timedOut = true; break }
            guard host.isConsoleOwner(), let current = host.application(pid: expected.pid),
                  BlockingAppsPolicy.sameProcess(expected, current) else { continue }
            do {
                let assertions = try host.activeAssertions()
                guard !BlockingAppsPolicy.select(assertions: assertions, applications: [current],
                    currentUID: host.currentUID, ownPID: host.ownPID,
                    allowAccessoryApps: allowAccessoryApps).isEmpty else { continue }
            } catch { result.error = String(describing: error); break }
            guard !cancelled(), host.now() < deadline else { continue }
            guard shouldRequest?(current) ?? true else { continue }
            let attempt = host.onMain(deadline: deadline, cancelled: cancelled) { permitted in
                guard permitted() && !cancelled() else { return .cancelled }
                guard host.now() < deadline else { return .timedOut }
                guard host.isConsoleOwner(), let fresh = host.application(pid: expected.pid),
                      BlockingAppsPolicy.sameProcess(expected, fresh) else { return .stale }
                do {
                    let freshAssertions = try host.activeAssertions()
                    guard !BlockingAppsPolicy.select(assertions: freshAssertions, applications: [fresh],
                        currentUID: host.currentUID, ownPID: host.ownPID,
                        allowAccessoryApps: allowAccessoryApps).isEmpty else { return .noLongerBlocking }
                } catch { return .unavailable(String(describing: error)) }
                guard permitted() && !cancelled() else { return .cancelled }
                guard host.now() < deadline else { return .timedOut }
                return host.normalQuit(expected, permitted: { permitted() && !cancelled() && host.now() < deadline })
                    ? .requested : .refused
            }
            switch attempt {
            case .requested: result.requestedApps.append(expected)
            case .cancelled: result.cancelled = true
            case .timedOut: result.timedOut = true
            case .unavailable(let error): result.error = error
            default: break
            }
            if result.cancelled || result.timedOut || result.error != nil { break }
        }
        // A successful request is not a closed application. Observe actual
        // process identity until all requested originals exit or time runs out.
        while !result.requestedApps.isEmpty && host.now() < deadline && !cancelled() {
            let waiting = result.requestedApps.filter { host.presence(of: $0) != .gone }
            if waiting.isEmpty { break }
            host.waitBriefly(until: deadline)
        }
        result.cancelled = result.cancelled || cancelled()
        result.terminatedApps = result.requestedApps.filter { host.presence(of: $0) == .gone }
        result.remainingApps = selected.filter { host.presence(of: $0) != .gone }
        result.timedOut = result.timedOut || (!result.cancelled && host.now() >= deadline && !result.remainingApps.isEmpty)
        return result
    }
}

struct ParsedPmsetBlockerLine: Equatable {
    let pid: Int32
    let processName: String
    let duration: String
    let kind: BlockingAssertionKind
    let assertionType: String
    let reason: String
    let rawLine: String
}

enum SleepBlockersCatalog {
    private static let systemAssertionTypes: Set<String> = [
        "PreventUserIdleSystemSleep", "PreventSystemSleep",
        "NoIdleSleepAssertion", "PreventSystemSleepAssertion"
    ]
    private static let displayAssertionTypes: Set<String> = [
        "PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion",
        "PreventUserIdleDisplaySleepAssertion"
    ]

    static func parsePmsetLine(_ rawLine: String) -> ParsedPmsetBlockerLine? {
        let trimmed = String(rawLine.trimmingCharacters(in: .whitespaces).prefix(400))
        guard trimmed.hasPrefix("pid ") else { return nil }
        let afterPID = trimmed.dropFirst(4)
        let pidDigits = afterPID.prefix(while: \.isNumber)
        guard !pidDigits.isEmpty, let pidValue = Int64(pidDigits),
              pidValue > 0, pidValue <= Int64(Int32.max) else { return nil }
        let afterDigits = afterPID.dropFirst(pidDigits.count)
        guard afterDigits.first == "(",
              let marker = afterDigits.range(of: "): [") else { return nil }
        let processName = String(afterDigits[afterDigits.index(after: afterDigits.startIndex)..<marker.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let afterBracketOpen = afterDigits[marker.upperBound...]
        guard let bracketClose = afterBracketOpen.range(of: "] ") else { return nil }
        let remainder = afterBracketOpen[bracketClose.upperBound...].trimmingCharacters(in: .whitespaces)
        let firstTokens = remainder.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard firstTokens.count >= 2 else { return nil }
        let candidateDuration = String(firstTokens[0])
        let hasDuration = candidateDuration.contains(":") && candidateDuration.allSatisfy { $0.isNumber || $0 == ":" }
        let duration = hasDuration ? candidateDuration : ""
        let assertionType = String(hasDuration ? firstTokens[1] : firstTokens[0])
        let kind: BlockingAssertionKind
        if systemAssertionTypes.contains(assertionType) { kind = .system }
        else if displayAssertionTypes.contains(assertionType) { kind = .display }
        else { return nil }

        var reason = ""
        if let namedRange = remainder.range(of: "named: \"") {
            let tail = remainder[namedRange.upperBound...]
            if let endQuote = tail.range(of: "\" Details:")?.lowerBound
                ?? tail.range(of: "\" Localized:")?.lowerBound
                ?? tail.range(of: "\" Timeout")?.lowerBound
                ?? tail.lastIndex(of: "\"") {
                reason = String(tail[..<endQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                reason = String(tail).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ParsedPmsetBlockerLine(
            pid: Int32(pidValue),
            processName: processName,
            duration: duration,
            kind: kind,
            assertionType: assertionType,
            reason: reason,
            rawLine: trimmed
        )
    }

    static func collect(pmsetOutput: String, now: Date = Date()) -> [SleepBlockerSnapshot] {
        collect(host: NativeBlockingAppsHost(), pmsetOutput: pmsetOutput, now: now)
    }

    /// Combines typed IOPM assertions and verified process identities with
    /// display-only pmset metadata. A pmset string never creates a quit target.
    static func collect(host: BlockingAppsHost, pmsetOutput: String, now: Date = Date()) -> [SleepBlockerSnapshot] {
        let pmsetLines = pmsetOutput.components(separatedBy: .newlines).compactMap(parsePmsetLine)
        var typedAssertions: [BlockingSleepAssertion] = []
        var quittableByPID: [Int32: BlockingAppIdentity] = [:]
        if host.isConsoleOwner(), let inventory = try? BlockingApps.inventory(host: host, allowAccessoryApps: true) {
            typedAssertions = inventory.assertions
            quittableByPID = Dictionary(uniqueKeysWithValues: inventory.applications.map { ($0.pid, $0) })
        }
        let allPIDs = Set(typedAssertions.map(\.pid)).union(pmsetLines.map(\.pid)).sorted()
        var snapshots: [SleepBlockerSnapshot] = []
        for pid in allPIDs {
            let pidAssertions = typedAssertions.filter { $0.pid == pid }
            let pidPmset = pmsetLines.filter { $0.pid == pid }
            let preventsSystem = pidAssertions.contains { $0.kind == .system } || pidPmset.contains { $0.kind == .system }
            let preventsDisplay = pidAssertions.contains { $0.kind == .display } || pidPmset.contains { $0.kind == .display }
            guard preventsSystem || preventsDisplay else { continue }

            let quitTarget = quittableByPID[pid]
            let metadata = host.processMetadata(pid: pid)
            let pmsetProcessName = pidPmset.first(where: { !$0.processName.isEmpty })?.processName
                ?? pidAssertions.first(where: { !$0.processName.isEmpty })?.processName
                ?? ""
            let processName = !pmsetProcessName.isEmpty ? pmsetProcessName : (metadata?.processName ?? "")
            let name = firstNonEmpty([
                quitTarget?.displayName,
                metadata?.displayName,
                pmsetProcessName,
                metadata?.processName
            ]) ?? "PID \(pid)"
            let bundleID = firstNonEmpty([quitTarget?.bundleID, metadata?.bundleID])
            let bundlePath = metadata?.bundlePath
                ?? quitTarget.flatMap { BlockingAppsPolicy.enclosingAppBundlePath(for: $0.executablePath) }

            let role: SleepBlockerRoleSnapshot
            if quitTarget != nil {
                role = .app
            } else if let uid = metadata?.uid, host.currentUID >= 500, uid == host.currentUID, uid != 0,
                      pid != host.ownPID,
                      !isSystemComponent(bundleID: bundleID, bundlePath: bundlePath, processName: processName) {
                role = .background
            } else {
                role = .system
            }

            var reasons: [String] = []
            for candidate in pidAssertions.map(\.name) + pidPmset.map(\.reason) {
                let cleaned = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty, !reasons.contains(cleaned) {
                    reasons.append(cleaned)
                }
            }
            if reasons.isEmpty {
                for fallbackType in pidAssertions.map(\.type) + pidPmset.map(\.assertionType) {
                    let cleaned = fallbackType.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty, !reasons.contains(cleaned) {
                        reasons.append(cleaned)
                    }
                }
            }

            let durationText: String
            if let earliest = pidAssertions.compactMap(\.startedAt).min() {
                durationText = formatElapsed(max(0, now.timeIntervalSince(earliest)))
            } else {
                durationText = pidPmset.map(\.duration).first(where: { !$0.isEmpty }) ?? ""
            }

            let rawLines = pidPmset.isEmpty
                ? pidAssertions.map { "pid \(pid)(\(processName.isEmpty ? name : processName)): \($0.type) named: \"\($0.name)\"" }
                : pidPmset.map(\.rawLine)

            snapshots.append(SleepBlockerSnapshot(
                pid: pid,
                name: name,
                processName: processName,
                bundleID: bundleID,
                bundlePath: bundlePath,
                role: role,
                preventsSystemSleep: preventsSystem,
                preventsDisplaySleep: preventsDisplay,
                reasons: reasons,
                durationText: durationText,
                rawLines: rawLines,
                fallbackSymbol: symbol(role: role, name: name, processName: processName),
                quitTarget: quitTarget
            ))
        }
        return snapshots.sorted { lhs, rhs in
            let leftRank = rank(lhs.role), rightRank = rank(rhs.role)
            if leftRank != rightRank { return leftRank < rightRank }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.pid < rhs.pid
        }
    }

    private static func rank(_ role: SleepBlockerRoleSnapshot) -> Int {
        switch role {
        case .app: return 0
        case .background: return 1
        case .system: return 2
        }
    }

    private static func firstNonEmpty(_ candidates: [String?]) -> String? {
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func isSystemComponent(bundleID: String?, bundlePath: String?, processName: String) -> Bool {
        if let lowerBundle = bundleID?.lowercased() {
            if BlockingAppsPolicy.excludedBundleIDs.contains(lowerBundle) || lowerBundle.hasPrefix("com.apple.") {
                return true
            }
        }
        if let bundlePath, BlockingAppsPolicy.isSystemPath(bundlePath) {
            return true
        }
        let lowerProcess = processName.lowercased()
        return ["powerd", "windowserver", "coreaudiod", "sharingd", "loginwindow", "launchd"].contains(lowerProcess)
    }

    private static func formatElapsed(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }

    static func symbol(role: SleepBlockerRoleSnapshot, name: String, processName: String) -> String {
        let token = (processName.isEmpty ? name : processName).lowercased()
        if token.contains("caffeinate") { return "cup.and.saucer.fill" }
        if token.contains("coreaudiod") || token.contains("audio") { return "speaker.wave.2.fill" }
        if token.contains("powerd") { return "bolt.shield.fill" }
        if token.contains("windowserver") { return "macwindow" }
        if token.contains("sharingd") || token.contains("screensharing") || token.contains("rapportd") {
            return "person.2.wave.2.fill"
        }
        if token.contains("backupd") { return "clock.arrow.circlepath" }
        if token.contains("bluetooth") { return "antenna.radiowaves.left.and.right" }
        switch role {
        case .app: return "app.fill"
        case .background: return "terminal.fill"
        case .system: return "gearshape.2.fill"
        }
    }
}

final class BlockingMainQuitGate {
    private let lock = NSLock()
    private var open = true
    func close() { lock.lock(); open = false; lock.unlock() }
    var permitted: Bool { lock.lock(); defer { lock.unlock() }; return open }
}

private final class MainQuitResult {
    private let lock = NSLock()
    private var value: BlockingQuitAttempt = .timedOut
    func set(_ value: BlockingQuitAttempt) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> BlockingQuitAttempt { lock.lock(); defer { lock.unlock() }; return value }
}

private final class NativeBlockingAppsHost: BlockingAppsHost {
    var currentUID: UInt32 { getuid() }
    var ownPID: Int32 { getpid() }
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    func isConsoleOwner() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let uid = session[kCGSessionUserIDKey as String] as? NSNumber else { return false }
        return uid.uint32Value == getuid() && session[kCGSessionOnConsoleKey as String] as? Bool == true
            && session[kCGSessionLoginDoneKey as String] as? Bool == true
    }
    func activeAssertions() throws -> [BlockingSleepAssertion] { try BlockingAssertionReader.read() }

    private func processInfo(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        let read = withUnsafeMutablePointer(to: &info) { proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size) }
        return read == size ? info : nil
    }
    private func startDate(_ info: proc_bsdinfo) -> Date {
        Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }
    func application(pid: Int32) -> BlockingAppIdentity? {
        guard let before = processInfo(pid: pid), before.pbi_uid == currentUID,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.launchDate != nil, let executable = app.executableURL?.path,
              let after = processInfo(pid: pid), before.pbi_uid == after.pbi_uid,
              before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec else { return nil }
        return BlockingAppIdentity(pid: pid, uid: after.pbi_uid, bundleID: app.bundleIdentifier ?? "",
            launchDate: startDate(after), displayName: app.localizedName ?? app.bundleIdentifier ?? "",
            activationRegular: app.activationPolicy == .regular, executablePath: executable,
            activationAccessory: app.activationPolicy == .accessory)
    }
    func processMetadata(pid: Int32) -> BlockingProcessMetadata? {
        let info = processInfo(pid: pid)
        let running = NSRunningApplication(processIdentifier: pid)
        let activeApp = (running?.isTerminated == false) ? running : nil
        let comm: String = {
            guard let pbi = info else { return "" }
            let full = withUnsafeBytes(of: pbi.pbi_name) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            if !full.isEmpty { return full }
            return withUnsafeBytes(of: pbi.pbi_comm) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
        }()
        let execPath = activeApp?.executableURL?.path ?? ""
        let execName = execPath.isEmpty ? "" : (execPath as NSString).lastPathComponent
        let displayName = activeApp?.localizedName ?? ""
        let processName = !comm.isEmpty ? comm : execName
        let bundleID = activeApp?.bundleIdentifier
        let bundlePath = activeApp?.bundleURL?.path
            ?? (execPath.isEmpty ? nil : BlockingAppsPolicy.enclosingAppBundlePath(for: execPath))
        if info == nil && activeApp == nil { return nil }
        return BlockingProcessMetadata(
            pid: pid,
            uid: info?.pbi_uid,
            displayName: displayName,
            processName: processName,
            bundleID: bundleID?.isEmpty == true ? nil : bundleID,
            bundlePath: bundlePath
        )
    }
    func presence(of identity: BlockingAppIdentity) -> BlockingProcessPresence {
        if let info = processInfo(pid: identity.pid) {
            return info.pbi_uid == identity.uid && startDate(info) == identity.launchDate ? .original : .gone
        }
        // Failure to inspect a process is not proof of termination. A missing
        // kernel PID (ESRCH), or a positively terminated AppKit object, is.
        if errno == ESRCH { return .gone }
        if let app = NSRunningApplication(processIdentifier: identity.pid), app.isTerminated { return .gone }
        return .unknown
    }
    func normalQuit(_ identity: BlockingAppIdentity, permitted: () -> Bool) -> Bool {
        guard Thread.isMainThread, permitted(), isConsoleOwner(),
              let fresh = application(pid: identity.pid), BlockingAppsPolicy.sameProcess(identity, fresh),
              let app = NSRunningApplication(processIdentifier: identity.pid), !app.isTerminated,
              permitted() else { return false }
        return app.terminate()
    }
    func onMain(deadline: TimeInterval, cancelled: @escaping () -> Bool,
                action: @escaping (@escaping () -> Bool) -> BlockingQuitAttempt) -> BlockingQuitAttempt {
        guard !Thread.isMainThread, now() < deadline, !cancelled() else { return .cancelled }
        let gate = BlockingMainQuitGate(), result = MainQuitResult(), completion = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            defer { completion.signal() }
            guard gate.permitted, !cancelled(), self.now() < deadline else { return }
            result.set(action { gate.permitted && !cancelled() && self.now() < deadline })
        }
        while now() < deadline && !cancelled() {
            if completion.wait(timeout: .now() + min(0.025, max(0, deadline - now()))) == .success {
                gate.close(); return result.get()
            }
        }
        gate.close()
        // The main block may have completed exactly as cancellation or the
        // deadline ended the loop. Preserve its observed request result rather
        // than losing a successful send at that boundary. Never wait longer.
        if completion.wait(timeout: .now()) == .success { return result.get() }
        return cancelled() ? .cancelled : .timedOut
    }
    func waitBriefly(until deadline: TimeInterval) {
        Thread.sleep(forTimeInterval: min(0.025, max(0, deadline - now())))
    }
}
