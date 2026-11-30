import AppKit
import SwiftUI

enum UILanguage: String, CaseIterable, Identifiable {
    case system, chinese = "zh-Hans", english = "en"
    var id: String { rawValue }
    var localeIdentifier: String {
        switch self {
        case .system: return Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "zh-Hans" : "en"
        default: return rawValue
        }
    }
}

enum DashboardPage: String, CaseIterable, Identifiable {
    case overview, protection, power, diagnostics, settings
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: return "shield.lefthalf.filled"
        case .protection: return "switch.2"
        case .power: return "battery.75percent"
        case .diagnostics: return "stethoscope"
        case .settings: return "gearshape"
        }
    }
}

enum UITrigger: String, CaseIterable, Identifiable {
    case manual, lid, hotCorner, idle
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .manual: return "moon.zzz"
        case .lid: return "laptopcomputer"
        case .hotCorner: return "arrow.up.left.and.arrow.down.right"
        case .idle: return "clock"
        }
    }
}

struct UITriggerPolicy: Equatable {
    var allSources = true
    var sources = Set(UITrigger.allCases)
    var allConfiguredCorners = true
    var selectedCorners = Set(["tl", "tr", "bl", "br"])
}

enum UIPowerScope: String, CaseIterable, Identifiable {
    case battery, adapter
    var id: String { rawValue }
    var commandFlag: String { self == .battery ? "-b" : "-c" }
}

struct UIPowerEdit: Equatable {
    let scope: UIPowerScope
    let key: String
    let original: Int
    let value: Int
}

struct UIPowerProfile: Equatable {
    var values: [String: Int] = [:]
    /// Canonical values: 0 = Automatic, 1 = Low power, 2 = High power.
    var supportedModes: [Int] = []
    var modeKey: String? = nil
    var available = false
}

struct UICorner: Identifiable, Equatable {
    let id: String
    var action: Int?
    var modifierSymbols: String
    init(id: String, action: Int? = nil, modifierSymbols: String = "") {
        self.id = id
        self.action = action
        self.modifierSymbols = modifierSymbols
    }
    var isSleep: Bool { action == 10 }
}

enum UIActualState: Equatable {
    case on, off, unknown, unavailable
    var key: String {
        switch self {
        case .on: return "state.on"
        case .off: return "state.off"
        case .unknown: return "state.unknown"
        case .unavailable: return "state.unavailable"
        }
    }
}

struct UIPermission: Identifiable {
    let id: String
    var titleKey: String
    var detailKey: String
    var ready: Bool
    var action: DashboardAction?
}

struct UISleepBlockerTarget: Hashable {
    let pid: Int32
    let uid: UInt32
    let bundleID: String
    let launchDate: Date
    let displayName: String
    let activationRegular: Bool
    let activationAccessory: Bool
    let executablePath: String
}

enum UISleepBlockerRole: String, Equatable {
    case app
    case background
    case system
}

struct UISleepBlocker: Identifiable, Equatable {
    let id: String
    let pid: Int32
    let name: String
    let processName: String
    let bundleID: String?
    let role: UISleepBlockerRole
    let preventsSystemSleep: Bool
    let preventsDisplaySleep: Bool
    let reasons: [String]
    let durationText: String
    let rawLines: [String]
    let icon: NSImage?
    let fallbackSymbol: String
    let target: UISleepBlockerTarget?

    var canQuit: Bool { role == .app && target != nil }

    static func == (lhs: UISleepBlocker, rhs: UISleepBlocker) -> Bool {
        lhs.id == rhs.id && lhs.pid == rhs.pid && lhs.name == rhs.name
            && lhs.processName == rhs.processName && lhs.bundleID == rhs.bundleID
            && lhs.role == rhs.role && lhs.preventsSystemSleep == rhs.preventsSystemSleep
            && lhs.preventsDisplaySleep == rhs.preventsDisplaySleep
            && lhs.reasons == rhs.reasons && lhs.durationText == rhs.durationText
            && lhs.rawLines == rhs.rawLines && lhs.fallbackSymbol == rhs.fallbackSymbol
            && lhs.target == rhs.target
    }
}

enum DashboardAction {
    case refresh
    case enableProtection
    case savePolicy(UITriggerPolicy)
    case sleepNow
    case displayOff
    case restoreProtection
    case setPaused(Bool)
    case setLogin(Bool)
    case setQuitBlockingApps(Bool)
    case quitBlocker(UISleepBlockerTarget)
    case quitAllBlockers([UISleepBlockerTarget])
    case setLanguage(UILanguage)
    case openHotCorners
    case openBluetoothSettings
    case repairInstallation
    case exportDiagnostics
    case uninstall(restorePower: Bool)
    case applyPower([UIPowerEdit])
    case restorePower
}

@MainActor
final class DashboardModel: ObservableObject {
    @Published var page: DashboardPage = .overview
    @Published var language: UILanguage = .system
    @Published var onboardingRequired = false
    @Published var isEnabled = false
    @Published var isPaused = false
    @Published var isBusy = false
    @Published var canCancelSleepPreparation = false
    @Published var serviceAvailable = true
    @Published var settingsReady = true
    @Published var powerPreferencesReady = true
    @Published var uninstallCleanupPending = false
    @Published var guardPending = false
    @Published var loginEnabled = false
    @Published var quitBlockingApps = false
    @Published var quitBlockingAppsConfirmation = false
    @Published var blockerCleanupDetail = ""
    @Published var statusKey = "guard.checking"
    @Published var detailKey = "guard.checking.detail"
    @Published var wifi: UIActualState = .unknown
    @Published var bluetooth: UIActualState = .unknown
    @Published var lowPower: UIActualState = .unknown
    @Published var lastTriggerKey = "event.none"
    @Published var lastTriggerDetail = ""
    @Published var lastRecoveryKey = "event.none"
    @Published var lastRecoveryDetail = ""
    @Published var feedbackKey: String? = nil
    @Published var feedbackDetail = ""
    @Published var feedbackIsError = false
    @Published var policy = UITriggerPolicy()
    @Published var savedPolicy = UITriggerPolicy()
    @Published var corners = [UICorner(id: "tl"), UICorner(id: "tr"), UICorner(id: "bl"), UICorner(id: "br")]
    @Published var powerProfiles: [UIPowerScope: UIPowerProfile] = [:]
    @Published var powerDrafts: [String: String] = [:]
    @Published var powerLoaded = false
    @Published var powerConflict = false
    @Published var hasPowerBackup = false
    @Published var powerErrorKey: String? = nil
    @Published var permissions: [UIPermission] = []
    @Published var sleepBlockers: [String] = []
    @Published var sleepBlockerItems: [UISleepBlocker] = []
    @Published var quittingBlockerPIDs: Set<Int32> = []
    @Published var blockersLoaded = false
    @Published var appVersion = DashboardModel.versionLabel(infoDictionary: Bundle.main.infoDictionary)
    private var onboardingCompleted = false
    private var onboardingDeferred = false
    private var onboardingCanConfigure = true
    var onAction: ((DashboardAction) -> Void)?

    func text(_ key: String) -> String { L10n.text(key, language: language) }
    func send(_ action: DashboardAction) { onAction?(action) }
    var policyDirty: Bool { policy != savedPolicy }
    var canUseActions: Bool { serviceAvailable && settingsReady && !isBusy && isEnabled && !onboardingRequired }
    var canQuitBlockers: Bool { settingsReady && serviceAvailable && !isBusy && !uninstallCleanupPending }
    var appSleepBlockers: [UISleepBlocker] { sleepBlockerItems.filter { $0.role == .app } }
    var otherSleepBlockers: [UISleepBlocker] { sleepBlockerItems.filter { $0.role != .app } }
    var powerDirty: Bool { !powerDrafts.isEmpty }

    func quitSleepBlocker(_ blocker: UISleepBlocker) {
        guard canQuitBlockers, blocker.canQuit, let target = blocker.target else { return }
        send(.quitBlocker(target))
    }

    func quitAllSleepBlockers() {
        let targets = appSleepBlockers.compactMap(\.target)
        guard canQuitBlockers, !targets.isEmpty else { return }
        send(.quitAllBlockers(targets))
    }

    static func versionLabel(infoDictionary: [String: Any]?) -> String {
        guard let value = infoDictionary?["CFBundleShortVersionString"] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Development" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Automatic refresh can offer setup once per process. A dismissed offer
    /// stays dismissed until an explicit request, without completing setup.
    func updateOnboarding(completed: Bool, canConfigure: Bool = true) {
        onboardingCompleted = completed
        onboardingCanConfigure = canConfigure
        if completed { onboardingDeferred = false }
        onboardingRequired = !completed && canConfigure && !onboardingDeferred
    }
    func deferOnboarding() {
        onboardingDeferred = true
        onboardingRequired = false
    }
    func showOnboarding() {
        guard !onboardingCompleted, onboardingCanConfigure, settingsReady, !isBusy else { return }
        onboardingDeferred = false
        onboardingRequired = true
    }

    func requestQuitBlockingApps(_ enabled: Bool) {
        guard settingsReady, serviceAvailable else { return }
        if !enabled && quitBlockingApps {
            guard !isBusy || canCancelSleepPreparation else { return }
            send(.setQuitBlockingApps(false))
        } else if enabled && !quitBlockingApps && !isBusy {
            quitBlockingAppsConfirmation = true
        }
    }
    func cancelQuitBlockingApps() { quitBlockingAppsConfirmation = false }
    func confirmQuitBlockingApps() {
        guard quitBlockingAppsConfirmation, settingsReady, serviceAvailable, !isBusy else { return }
        quitBlockingAppsConfirmation = false
        send(.setQuitBlockingApps(true))
    }

    func draftID(_ scope: UIPowerScope, _ key: String) -> String { "\(scope.rawValue).\(key)" }
    func draft(_ scope: UIPowerScope, _ key: String) -> String {
        powerDrafts[draftID(scope, key)] ?? powerProfiles[scope]?.values[key].map(String.init) ?? ""
    }
    func setDraft(_ value: String, scope: UIPowerScope, key: String) {
        let id = draftID(scope, key)
        if let original = powerProfiles[scope]?.values[key], value == String(original) {
            powerDrafts.removeValue(forKey: id)
        } else {
            powerDrafts[id] = value
        }
        powerErrorKey = nil
    }
    func powerEdits() -> [UIPowerEdit]? {
        var edits: [UIPowerEdit] = []
        for scope in UIPowerScope.allCases {
            guard let profile = powerProfiles[scope] else { continue }
            for (key, original) in profile.values {
                guard let draft = powerDrafts[draftID(scope, key)] else { continue }
                guard let value = Int(draft), String(value) == draft.trimmingCharacters(in: .whitespaces) else { return nil }
                if key == "displaysleep" || key == "sleep" {
                    guard (0...1440).contains(value) else { return nil }
                } else {
                    guard key == profile.modeKey, profile.supportedModes.contains(value) else { return nil }
                }
                edits.append(UIPowerEdit(scope: scope, key: key, original: original, value: value))
            }
        }
        return edits
    }
    func applyPower() {
        guard settingsReady, powerPreferencesReady, serviceAvailable, !isBusy, !powerConflict else { return }
        guard let edits = powerEdits(), !edits.isEmpty else {
            powerErrorKey = "power.validation"
            return
        }
        if guardPending && edits.contains(where: { $0.key == powerProfiles[$0.scope]?.modeKey }) {
            powerErrorKey = "power.modeLocked"
            return
        }
        send(.applyPower(edits))
    }

    /// GUI previews and screenshots use this model; all actions stay local.
    static func mock(language: UILanguage = .english, page: DashboardPage = .overview) -> DashboardModel {
        let model = DashboardModel()
        model.language = language
        model.page = page
        model.updateOnboarding(completed: true)
        model.isEnabled = true
        model.statusKey = "guard.ready"
        model.detailKey = "guard.ready.detail"
        model.wifi = .on
        model.bluetooth = .on
        model.lowPower = .off
        model.lastTriggerKey = "trigger.lid"
        model.lastTriggerDetail = "10:42"
        model.lastRecoveryKey = "recovery.unlocked"
        model.lastRecoveryDetail = "10:44"
        model.corners = [UICorner(id: "tl"), UICorner(id: "tr", action: 10), UICorner(id: "bl"), UICorner(id: "br", action: 14)]
        model.powerProfiles = [.battery: UIPowerProfile(values: ["displaysleep": 5, "sleep": 10, "powermode": 0], supportedModes: [0, 1], modeKey: "powermode", available: true), .adapter: UIPowerProfile(values: ["displaysleep": 15, "sleep": 30, "powermode": 0], supportedModes: [0, 1, 2], modeKey: "powermode", available: true)]
        model.powerLoaded = true
        model.blockersLoaded = true
        let mockLaunch = Date(timeIntervalSince1970: 1_700_000_000)
        let firstTarget = UISleepBlockerTarget(
            pid: 47769, uid: 501, bundleID: "org.example.Assistant", launchDate: mockLaunch,
            displayName: "Desktop Assistant", activationRegular: true, activationAccessory: false,
            executablePath: "/Applications/Desktop Assistant.app/Contents/MacOS/Desktop Assistant"
        )
        let secondTarget = UISleepBlockerTarget(
            pid: 17049, uid: 501, bundleID: "org.example.RemoteViewer", launchDate: mockLaunch,
            displayName: "Remote Session", activationRegular: false, activationAccessory: true,
            executablePath: "/Applications/Remote Session.app/Contents/MacOS/Remote Session"
        )
        model.sleepBlockerItems = [
            UISleepBlocker(
                id: "47769-org.example.Assistant", pid: 47769, name: "Desktop Assistant",
                processName: "Desktop Assistant", bundleID: "org.example.Assistant", role: .app,
                preventsSystemSleep: true, preventsDisplaySleep: false,
                reasons: ["Active desktop session"], durationText: "01:24:10",
                rawLines: ["pid 47769(Desktop Assistant): [0x0001] 01:24:10 NoIdleSleepAssertion named: \"Active desktop session\""],
                icon: mockBadgeIcon(symbol: "sparkles.rectangle.stack.fill", color: .systemOrange),
                fallbackSymbol: "app.fill", target: firstTarget
            ),
            UISleepBlocker(
                id: "17049-org.example.RemoteViewer", pid: 17049, name: "Remote Session",
                processName: "RemoteSession", bundleID: "org.example.RemoteViewer", role: .app,
                preventsSystemSleep: true, preventsDisplaySleep: true,
                reasons: ["Remote Disable Idle System Sleep"], durationText: "00:42:18",
                rawLines: ["pid 17049(RemoteSession): [0x0002] 00:42:18 PreventUserIdleSystemSleep named: \"Remote Disable Idle System Sleep\""],
                icon: mockBadgeIcon(symbol: "display.2", color: .systemBlue),
                fallbackSymbol: "app.fill", target: secondTarget
            ),
            UISleepBlocker(
                id: "356-system-powerd", pid: 356, name: "powerd",
                processName: "powerd", bundleID: nil, role: .system,
                preventsSystemSleep: true, preventsDisplaySleep: false,
                reasons: ["Powerd - Prevent sleep while display is on"], durationText: "03:15:00",
                rawLines: ["pid 356(powerd): [0x0003] 03:15:00 PreventUserIdleSystemSleep named: \"Powerd - Prevent sleep while display is on\""],
                icon: nil, fallbackSymbol: "bolt.shield.fill", target: nil
            )
        ]
        model.sleepBlockers = model.sleepBlockerItems.flatMap(\.rawLines)
        model.permissions = [UIPermission(id: "bluetooth", titleKey: "permission.bluetooth", detailKey: "permission.ready", ready: true, action: nil), UIPermission(id: "helper", titleKey: "permission.helper", detailKey: "permission.ready", ready: true, action: nil)]
        model.onAction = { [weak model] action in
            guard let model else { return }
            switch action {
            case .savePolicy(let policy): model.savedPolicy = policy
            case .setPaused(let paused): model.isPaused = paused
            case .setLogin(let enabled): model.loginEnabled = enabled
            case .setQuitBlockingApps(let enabled): model.quitBlockingApps = enabled
            case .quitBlocker(let target):
                model.sleepBlockerItems.removeAll { $0.target == target }
                model.sleepBlockers = model.sleepBlockerItems.flatMap(\.rawLines)
                model.feedbackKey = "mock.action"; model.feedbackIsError = false
            case .quitAllBlockers(let targets):
                let targetSet = Set(targets)
                model.sleepBlockerItems.removeAll { item in item.target.map(targetSet.contains) == true }
                model.sleepBlockers = model.sleepBlockerItems.flatMap(\.rawLines)
                model.feedbackKey = "mock.action"; model.feedbackIsError = false
            case .setLanguage(let language): model.language = language
            case .enableProtection: model.updateOnboarding(completed: true); model.isEnabled = true
            default: model.feedbackKey = "mock.action"; model.feedbackIsError = false
            }
        }
        return model
    }

    private static func mockBadgeIcon(symbol: String, color: NSColor) -> NSImage {
        let size = NSSize(width: 64, height: 64)
        return NSImage(size: size, flipped: false) { bounds in
            let rect = bounds.insetBy(dx: 4, dy: 4)
            let path = NSBezierPath(roundedRect: rect, xRadius: 13, yRadius: 13)
            color.withAlphaComponent(0.9).setFill()
            path.fill()
            let configuration = NSImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) {
                let glyphSize = glyph.size
                let origin = NSPoint(
                    x: (bounds.width - glyphSize.width) / 2,
                    y: (bounds.height - glyphSize.height) / 2
                )
                glyph.draw(in: NSRect(origin: origin, size: glyphSize))
            }
            return true
        }
    }
}
