import AppKit
import Combine
import Foundation
import ServiceManagement

public enum LoginItemStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

public protocol LoginItemControlling: Sendable {
    var isTranslocatedOrReadOnlyVolume: Bool { get }
    func status() -> LoginItemStatus
    func register() throws
    func unregister() throws
    @MainActor func openSystemSettingsLoginItems()
}

public struct SystemLoginItemController: LoginItemControlling {
    public init() {}

    private var isRealAppRuntime: Bool {
        guard ProcessInfo.processInfo.environment["MIFIBAR_SMOKE_EXIT_AFTER"] == nil else {
            return false
        }
        return Bundle.main.bundleURL.pathExtension == "app"
    }

    public var isTranslocatedOrReadOnlyVolume: Bool {
        let url = Bundle.main.bundleURL
        if url.path.contains("/AppTranslocation/") {
            return true
        }
        return (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    public func status() -> LoginItemStatus {
        guard isRealAppRuntime else { return .notFound }
        switch SMAppService.mainApp.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    public func register() throws {
        guard isRealAppRuntime else { return }
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        guard isRealAppRuntime else { return }
        try SMAppService.mainApp.unregister()
    }

    @MainActor
    public func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

public final class InMemoryLoginItemController: LoginItemControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var currentStatus: LoginItemStatus
    public var simulatedTranslocated: Bool
    public var postRegisterStatus: LoginItemStatus = .enabled
    public var registerError: Error?
    public var clearErrorOnUnregister: Bool = false

    public init(initialStatus: LoginItemStatus = .notFound, simulatedTranslocated: Bool = false) {
        self.currentStatus = initialStatus
        self.simulatedTranslocated = simulatedTranslocated
    }

    public var isTranslocatedOrReadOnlyVolume: Bool {
        lock.withLock { simulatedTranslocated }
    }

    public func status() -> LoginItemStatus {
        lock.withLock { currentStatus }
    }

    public func setStatus(_ newStatus: LoginItemStatus) {
        lock.withLock { currentStatus = newStatus }
    }

    public func register() throws {
        try lock.withLock {
            if let err = registerError {
                currentStatus = postRegisterStatus
                throw err
            }
            currentStatus = postRegisterStatus
        }
    }

    public func unregister() throws {
        lock.withLock {
            currentStatus = .notRegistered
            if clearErrorOnUnregister {
                registerError = nil
                postRegisterStatus = .enabled
            }
        }
    }

    @MainActor
    public func openSystemSettingsLoginItems() {}
}

public struct BackgroundSamplingConfig: Equatable, Sendable {
    public var isEnabled: Bool
    public var periodicInterval: TimeInterval
    public var periodicLeewaySeconds: Int
    public var settleDelayNanoseconds: UInt64
    public var dropConfirmDelayNanoseconds: UInt64

    public init(
        isEnabled: Bool,
        periodicInterval: TimeInterval = 300.0,
        periodicLeewaySeconds: Int = 30,
        settleDelayNanoseconds: UInt64 = 3_000_000_000,
        dropConfirmDelayNanoseconds: UInt64 = 3_000_000_000
    ) {
        self.isEnabled = isEnabled
        self.periodicInterval = max(1.0, periodicInterval)
        self.periodicLeewaySeconds = max(0, periodicLeewaySeconds)
        self.settleDelayNanoseconds = settleDelayNanoseconds
        self.dropConfirmDelayNanoseconds = dropConfirmDelayNanoseconds
    }

    public static var production: BackgroundSamplingConfig {
        BackgroundSamplingConfig(
            isEnabled: ProcessInfo.processInfo.environment["MIFIBAR_SMOKE_EXIT_AFTER"] == nil
        )
    }

    public static let disabled = BackgroundSamplingConfig(isEnabled: false)
}

private final class NotificationTokenBag {
    var tokens: [NSObjectProtocol] = []
    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

private final class LifecycleTeardownBag: @unchecked Sendable {
    private let lock = NSLock()
    private var routeMonitor: GatewayRouteMonitor?
    private var timers: [String: DispatchSourceTimer] = [:]
    private var taskCancels: [String: () -> Void] = [:]

    func setRouteMonitor(_ monitor: GatewayRouteMonitor) {
        lock.withLock {
            routeMonitor = monitor
        }
    }

    func setTimer(_ timer: DispatchSourceTimer?, key: String) {
        lock.withLock {
            if let timer {
                timers[key] = timer
            } else {
                timers.removeValue(forKey: key)
            }
        }
    }

    func setTaskCancel(_ cancel: (() -> Void)?, key: String) {
        lock.withLock {
            if let cancel {
                taskCancels[key] = cancel
            } else {
                taskCancels.removeValue(forKey: key)
            }
        }
    }

    func teardownAll() {
        let (monitor, activeTimers, activeCancels) = lock.withLock {
            let m = routeMonitor
            let t = Array(timers.values)
            let c = Array(taskCancels.values)
            timers.removeAll()
            taskCancels.removeAll()
            return (m, t, c)
        }
        monitor?.onNetworkChange = nil
        monitor?.onWillSleep = nil
        monitor?.onSleepOrWake = nil
        monitor?.stop()
        for timer in activeTimers {
            timer.cancel()
        }
        for cancel in activeCancels {
            cancel()
        }
    }

    deinit {
        teardownAll()
    }
}

@MainActor
public final class MiFiViewModel: ObservableObject {
    /// Factory default LAN management IP on ZTE F50 Pro (`MU3356`).
    public static let defaultGatewayIP = "192.168.0.1"
    /// Interval between periodic silent background update checks when `autoCheckUpdates` is enabled (24 hours).
    public static let autoUpdateCheckInterval: TimeInterval = 24 * 3600
    /// Default duration for transient bottom toast notifications.
    public static let defaultToastDuration: TimeInterval = 2.6
    /// Duration for actionable or warning bottom toast notifications (e.g. missing password prompt).
    public static let actionToastDuration: TimeInterval = 3.0

    // MARK: - Published Preferences
    @Published public var appearance: AppAppearance
    @Published public var presetAccent: PresetAccent
    @Published public var customAccentHex: String?
    @Published public var gatewayIP: String
    @Published public private(set) var launchAtLogin: Bool
    @Published public private(set) var autoHideWhenDisconnected: Bool
    @Published public private(set) var autoCheckUpdates: Bool
    @Published public private(set) var includePrereleaseUpdates: Bool
    @Published public private(set) var allowUnverifiedZteWrites: Bool
    @Published public private(set) var gatewayBackendMode: GatewayBackendMode
    @Published public private(set) var openWrtHost: String
    @Published public private(set) var openWrtUsername: String
    @Published public private(set) var isExportingDiagnostic: Bool = false
    @Published public private(set) var needsLoginItemApproval: Bool = false
    @Published public private(set) var launchAtLoginSyncRevision: UInt64 = 0

    // MARK: - Published Runtime State
    @Published public var selectedTab: MainTab {
        didSet {
            if selectedTab != oldValue, isPopoverOpen, isOnline {
                Task { [weak self] in
                    await self?.refreshActiveTabDetails()
                }
            }
        }
    }
    @Published public var isSettingsOpen: Bool = false {
        didSet {
            if isSettingsOpen, toastShowsOpenSettings {
                toastDismissTask?.cancel()
                toastText = nil
                toastShowsOpenSettings = false
            }
            if !isSettingsOpen {
                pendingCalibrationCard = nil
            }
        }
    }
    public private(set) var pendingCalibrationCard: SimCardOption? = nil
    @Published public var isPopoverOpen: Bool = false
    @Published public var isOnline: Bool = false
    @Published public var isConnecting: Bool = false
    @Published public var isOnTargetNetwork: Bool = true
    @Published public private(set) var isInitialBootstrapPending: Bool = false
    @Published public private(set) var hasPollFailedInCurrentEpoch: Bool = false
    @Published public var snapshot: OverviewSnapshot?
    @Published public var onlineDevices: [ConnectedDevice] = []
    @Published public var blockedDevices: [BlockedDevice] = []
    @Published public var aclMode: String = "2"
    @Published public var smsItems: [SmsItem] = []
    @Published public var smsUsedCount: Int = 0
    @Published public var smsTotalCapacity: Int = 150
    @Published public var isWriteBusy: Bool = false
    @Published public var switchingTargetSim: SimCardOption?
    @Published public var toastText: String?
    @Published public var toastShowsOpenSettings: Bool = false
    public private(set) var lastToastDurationSeconds: TimeInterval = 0
    @Published public var connectionFeedbackText: String?
    @Published public var connectionFeedbackIsError: Bool = false
    @Published public private(set) var updateState: AppUpdateState = .idle
    @Published public var smsDraftRecipient: String {
        didSet {
            if smsDraftRecipient != oldValue {
                defaults.set(smsDraftRecipient, forKey: Keys.smsDraftRecipient)
            }
        }
    }
    @Published public var smsDraftBody: String {
        didSet {
            if smsDraftBody != oldValue {
                defaults.set(smsDraftBody, forKey: Keys.smsDraftBody)
            }
        }
    }

    // MARK: - Internal Dependencies & State

    private enum Keys {
        static let appearance = "com.mifibar.pref.appearance"
        static let presetAccent = "com.mifibar.pref.presetAccent"
        static let customAccentHex = "com.mifibar.pref.customAccentHex"
        static let gatewayIP = "com.mifibar.pref.gatewayIP"
        static let gatewayManuallyPinned = "com.mifibar.pref.gatewayManuallyPinned"
        static let autoHide = "com.mifibar.pref.autoHide"
        static let autoCheckUpdates = "com.mifibar.pref.autoCheckUpdates"
        static let includePrereleaseUpdates = "com.mifibar.pref.includePrereleaseUpdates"
        static let allowUnverifiedWrites = "com.mifibar.pref.allowUnverifiedWrites"
        static let gatewayBackendMode = "com.mifibar.pref.gatewayBackendMode"
        static let openWrtHost = "com.mifibar.pref.openWrtHost"
        static let openWrtUsername = "com.mifibar.pref.openWrtUsername"
        static let lastUpdateCheckTimestamp = "com.mifibar.pref.lastUpdateCheckTimestamp"
        static let supportedCards = "com.mifibar.pref.supportedCards"
        static let simSlotScheme = "com.mifibar.pref.simSlotScheme"
        static let cachedSnapshot = "com.mifibar.cache.snapshot"
        static let cachedSnapshotIP = "com.mifibar.cache.snapshotIP"
        static let cachedDeviceScope = "com.mifibar.cache.deviceScope"
        static let smsDraftRecipient = "com.mifibar.draft.smsRecipient"
        static let smsDraftBody = "com.mifibar.draft.smsBody"
    }

    private let defaults: UserDefaults
    private let credentials: CredentialStoring
    private let routerClient: RouterClient
    private let ledgerStore: TrafficLedgerStore
    private let routeMonitor: GatewayRouteMonitor
    private let loginItems: LoginItemControlling
    private let appUpdater: AppUpdater
    private let backgroundSampling: BackgroundSamplingConfig
    private let nowProvider: @Sendable () -> Date

    private struct ActiveCellRadioCache {
        var identity: String
        var primaryBand: String?
        var fallbackBandToken: String?
        var bandwidthToken: String?
        var pciText: String
        var qciLabel: String?
        var modulationSummary: String?
        var compactModulationText: String?
        var modulationCapturedAt: Date?
        var sinr: Double?
        var sinrGrade: SignalGrade?
        var sinrRsrpAtCapture: Double?
        var sinrCapturedAt: Date?
        var rsrq: Double?
        var rsrqGrade: SignalGrade?
        var rsrqRsrpAtCapture: Double?
        var rsrqCapturedAt: Date?
    }

    private struct DerivedDevicesInputs: Equatable {
        var stations: [RawStationEntry]
        var userIpAddr: String
        var aclMode: String
        var blockedMacs: Set<String>
        var localIdentity: LocalNetworkIdentity
    }

    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()
    private var lastPersistedSupportedCardsRaw: [String]?
    private var lastPersistedSimSlotSchemeRaw: String?
    private var lastPersistedCachedSnapshot: OverviewSnapshot?
    private var lastPersistedCachedSnapshotIP: String?
    private var pendingCachedSnapshotToFlush: (snapshot: OverviewSnapshot, ip: String)?
    private var lastCachedSnapshotPersistedAt: Date?
    private static let cachedSnapshotCoalesceInterval: TimeInterval = 60.0

    private var cachedLocalIdentity: LocalNetworkIdentity?
    private var lastDerivedDevicesInputs: DerivedDevicesInputs?
    private var shouldClearReadAuthLatchOnNextPoll: Bool = false
    private var lastDeviceScopeContext: (ip: String, modelToken: String, scope: String)?

    private var lastRawStations: [RawStationEntry] = []
    private var lastUserIpAddr: String = ""
    private var lastActiveCellRadio: ActiveCellRadioCache?
    private var lastObservedRouterIPs: [String] = []
    private var sessionEpoch: UInt64 = 0
    private var popoverCloseGeneration: UInt64 = 0
    private var credentialMutationEpoch: UInt64 = 0
    private var overviewRequestSeq: UInt64 = 0
    private var lastAppliedOverviewSeq: UInt64 = 0
    private var lastSyncedSmsEpoch: UInt64?
    private var updateActionGeneration: UInt64 = 0

    private let teardownBag = LifecycleTeardownBag()
    private var pollLoopTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(pollLoopTask.map { t in { t.cancel() } }, key: "pollLoop") }
    }
    private var inFlightPollTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(inFlightPollTask.map { t in { t.cancel() } }, key: "inFlightPoll") }
    }
    private var inFlightPollIncludesDetails: Bool = false
    private var inFlightPollIsPostWrite: Bool = false
    private var activeTabDetailTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(activeTabDetailTask.map { t in { t.cancel() } }, key: "activeTabDetail") }
    }
    private var toastDismissTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(toastDismissTask.map { t in { t.cancel() } }, key: "toastDismiss") }
    }
    private var graceTimerTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(graceTimerTask.map { t in { t.cancel() } }, key: "graceTimer") }
    }
    private var updateActionTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(updateActionTask.map { t in { t.cancel() } }, key: "updateAction") }
    }
    private var autoUpdateCheckTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(autoUpdateCheckTask.map { t in { t.cancel() } }, key: "autoUpdateCheck") }
    }
    private var periodicUpdateLoopTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(periodicUpdateLoopTask.map { t in { t.cancel() } }, key: "periodicUpdateLoop") }
    }
    private var localIdentityRefreshTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(localIdentityRefreshTask.map { t in { t.cancel() } }, key: "localIdentityRefresh") }
    }
    private var hasCompletedLaunchUpdateCheck: Bool = false
    private var lastSilentUpdateFailureAt: Date?
    private var graceDeadline: Date = .distantPast
    @Published private var isInGracePeriod: Bool = false

    // Background unauthenticated overview sampling state (strictly single-IP, 0 detail GETs, 0 LOGIN)
    private var isSystemSleeping: Bool = false
    private var isForeignGatewayInCurrentEpoch: Bool = false
    private var consecutiveBackgroundFailures: Int = 0
    private var backgroundPeriodicTimer: DispatchSourceTimer? {
        didSet { teardownBag.setTimer(backgroundPeriodicTimer, key: "bgPeriodic") }
    }
    private var backgroundMidnightTimer: DispatchSourceTimer? {
        didSet { teardownBag.setTimer(backgroundMidnightTimer, key: "bgMidnight") }
    }
    private var backgroundSettleTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(backgroundSettleTask.map { t in { t.cancel() } }, key: "bgSettle") }
    }
    private var backgroundDropConfirmTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(backgroundDropConfirmTask.map { t in { t.cancel() } }, key: "bgDropConfirm") }
    }
    private var backgroundSampleInFlightTask: Task<Void, Never>? {
        didSet { teardownBag.setTaskCancel(backgroundSampleInFlightTask.map { t in { t.cancel() } }, key: "bgSampleInFlight") }
    }
    private let calendarOrZoneTokenBag = NotificationTokenBag()

    // MARK: - Initializers

    public convenience init() {
        let defs = UserDefaults.standard
        let creds = ClassicKeychainStore()
        let client = RouterClient(credentials: creds)
        let ledger = TrafficLedgerStore(defaults: defs)
        let monitor = GatewayRouteMonitor()
        self.init(
            defaults: defs,
            credentials: creds,
            routerClient: client,
            ledgerStore: ledger,
            routeMonitor: monitor,
            loginItems: SystemLoginItemController(),
            backgroundSampling: .production
        )
    }

    public init(
        defaults: UserDefaults,
        credentials: CredentialStoring,
        routerClient: RouterClient,
        ledgerStore: TrafficLedgerStore,
        routeMonitor: GatewayRouteMonitor = GatewayRouteMonitor(),
        loginItems: LoginItemControlling = InMemoryLoginItemController(),
        appUpdater: AppUpdater? = nil,
        backgroundSampling: BackgroundSamplingConfig = .disabled,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.credentials = credentials
        self.routerClient = routerClient
        self.ledgerStore = ledgerStore
        self.routeMonitor = routeMonitor
        self.loginItems = loginItems
        self.appUpdater = appUpdater ?? AppUpdater()
        self.backgroundSampling = backgroundSampling
        self.nowProvider = nowProvider

        self.appearance = AppAppearance(rawValue: defaults.string(forKey: Keys.appearance) ?? "") ?? .system
        self.presetAccent = PresetAccent(rawValue: defaults.string(forKey: Keys.presetAccent) ?? "") ?? .indigo
        self.customAccentHex = defaults.string(forKey: Keys.customAccentHex)

        if let storedIP = defaults.string(forKey: Keys.gatewayIP),
           GatewayIPValidator.isValidRFC1918(storedIP) {
            self.gatewayIP = storedIP
        } else if let lastVerifiedIP = defaults.string(forKey: Keys.cachedSnapshotIP),
                  GatewayIPValidator.isValidRFC1918(lastVerifiedIP) {
            self.gatewayIP = lastVerifiedIP
            defaults.set(lastVerifiedIP, forKey: Keys.gatewayIP)
        } else {
            self.gatewayIP = Self.defaultGatewayIP
        }

        if defaults.object(forKey: Keys.autoHide) == nil {
            self.autoHideWhenDisconnected = false
        } else {
            self.autoHideWhenDisconnected = defaults.bool(forKey: Keys.autoHide)
        }
        if defaults.object(forKey: Keys.autoCheckUpdates) == nil {
            self.autoCheckUpdates = false
        } else {
            self.autoCheckUpdates = defaults.bool(forKey: Keys.autoCheckUpdates)
        }
        if defaults.object(forKey: Keys.includePrereleaseUpdates) == nil {
            self.includePrereleaseUpdates = false
        } else {
            self.includePrereleaseUpdates = defaults.bool(forKey: Keys.includePrereleaseUpdates)
        }
        self.allowUnverifiedZteWrites = defaults.bool(forKey: Keys.allowUnverifiedWrites)
        self.gatewayBackendMode = GatewayBackendMode(
            rawValue: defaults.string(forKey: Keys.gatewayBackendMode) ?? ""
        ) ?? .auto
        self.openWrtHost = defaults.string(forKey: Keys.openWrtHost) ?? ""
        self.openWrtUsername = defaults.string(forKey: Keys.openWrtUsername) ?? "root"
        let backendMode = GatewayBackendMode(
            rawValue: defaults.string(forKey: Keys.gatewayBackendMode) ?? ""
        ) ?? .auto
        let backendHost = defaults.string(forKey: Keys.openWrtHost) ?? ""
        let backendUser = defaults.string(forKey: Keys.openWrtUsername) ?? "root"
        Task { [routerClient] in
            await routerClient.configureBackend(
                mode: backendMode,
                openWrtHost: backendHost.isEmpty ? nil : backendHost,
                openWrtUsername: backendUser
            )
        }
        self.launchAtLogin = (loginItems.status() == .enabled)

        self.selectedTab = .overview
        self.smsDraftRecipient = defaults.string(forKey: Keys.smsDraftRecipient) ?? ""
        self.smsDraftBody = defaults.string(forKey: Keys.smsDraftBody) ?? ""
        self.teardownBag.setRouteMonitor(routeMonitor)

        self.lastPersistedSupportedCardsRaw = defaults.stringArray(forKey: Keys.supportedCards)
        self.lastPersistedSimSlotSchemeRaw = defaults.string(forKey: Keys.simSlotScheme)
        self.lastPersistedCachedSnapshotIP = defaults.string(forKey: Keys.cachedSnapshotIP)

        // Restore cached snapshot (with live speeds & transient read-auth banner nil until first refresh)
        if defaults.string(forKey: Keys.cachedSnapshotIP) == self.gatewayIP,
           let data = defaults.data(forKey: Keys.cachedSnapshot),
           var cached = try? self.jsonDecoder.decode(OverviewSnapshot.self, from: data) {
            cached.downloadMbps = nil
            cached.uploadMbps = nil
            cached.readAuthErrorMessage = nil
            self.snapshot = cached
            self.lastPersistedCachedSnapshot = cached
            if let savedScope = defaults.string(forKey: Keys.cachedDeviceScope)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !savedScope.isEmpty {
                // View-only scope switch for offline display; NEVER claim `legacyOwnerDeviceScope` or probe ARP before real HTTP confirmation.
                self.ledgerStore.setActiveDeviceScope(savedScope, canClaimLegacySlots: false)
                self.lastDeviceScopeContext = (
                    ip: self.gatewayIP,
                    modelToken: Self.modelScopeToken(for: cached),
                    scope: savedScope
                )
            }
        }
    }

    // MARK: - Computed State

    public var isWriteLocked: Bool {
        isWriteBusy
    }

    /// Transient-only bottom-left status text (empty in normal online state so there is zero static noise).
    public var footerStatusText: String {
        if let target = switchingTargetSim {
            return "正在切换至 \(target.shortTitle(for: currentSimSlotScheme))…"
        }
        if isWriteBusy {
            return "正在执行操作…"
        }
        if isConnecting && !isOnline {
            return "正在同步…"
        }
        if !isOnline {
            return "未连接到设备"
        }
        return ""
    }

    public var shouldShowStatusItem: Bool {
        !autoHideWhenDisconnected || isPopoverOpen || isWriteBusy || isInGracePeriod || isOnTargetNetwork
    }

    public var lastOfflineTrafficHint: String {
        ledgerStore.lastOfflineHint(
            supportedCards: supportedCards,
            scheme: currentSimSlotScheme,
            preferredSim: snapshot?.activeSim,
            now: nowProvider()
        )
    }

    public var currentSimSlotScheme: SimSlotScheme {
        if let scheme = snapshot?.simSlotScheme {
            return scheme
        }
        if let saved = defaults.string(forKey: Keys.simSlotScheme),
           let decoded = SimSlotScheme(rawValue: saved) {
            return decoded
        }
        return .f50ProDualPhysicalAndEsim
    }

    /// Hardware-supported SIM slots reported by the active ZTE MiFi unit, persisted for offline Settings use.
    public var supportedCards: [SimCardOption] {
        if let cards = snapshot?.supportedCards, !cards.isEmpty {
            return cards
        }
        if let saved = defaults.stringArray(forKey: Keys.supportedCards) {
            let decoded = saved.compactMap(SimCardOption.init(rawValue:))
            if !decoded.isEmpty {
                return decoded
            }
        }
        return SimCardOption.defaultSupportedCards
    }

    public var supportsSimSwitching: Bool {
        currentSimSlotScheme != .singlePhysical && supportedCards.count > 1
    }

    // MARK: - Persistence & Local Identity Helpers

    private static func isMU3353Snapshot(_ snap: OverviewSnapshot) -> Bool {
        snap.modelName.uppercased() == "MU3353" || snap.firmwareVersion.uppercased().contains("MU3353")
    }

    private static func modelScopeToken(for snap: OverviewSnapshot) -> String {
        let modelToken = snap.modelName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return modelToken.isEmpty ? snap.deviceFamily.rawValue : modelToken
    }

    private func syncLedgerDeviceScope(for snap: OverviewSnapshot, ip: String) {
        let modelToken = Self.modelScopeToken(for: snap)
        let fallbackModelScope = "model:\(modelToken)@\(ip)"
        let scope: String
        if let rawMac = routeMonitor.lookupGatewayMac(gatewayIP: ip)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawMac.isEmpty {
            let macScope = "mac:\(ZteCrypto.shortCardHash(rawMac))"
            ledgerStore.migrateDeviceScopeIfNeeded(from: fallbackModelScope, to: macScope)
            scope = macScope
        } else if let ctx = lastDeviceScopeContext,
                  ctx.ip == ip,
                  ctx.modelToken == modelToken,
                  ctx.scope.hasPrefix("mac:") {
            // Preserve the existing hardware MAC scope across transient ARP cache misses for the same IP & model.
            scope = ctx.scope
        } else {
            scope = fallbackModelScope
        }

        lastDeviceScopeContext = (ip: ip, modelToken: modelToken, scope: scope)
        let isMU3353 = Self.isMU3353Snapshot(snap)
        let prevScope = ledgerStore.activeDeviceScope
        ledgerStore.setActiveDeviceScope(scope, canClaimLegacySlots: !isMU3353)
        if defaults.string(forKey: Keys.cachedDeviceScope) != scope {
            defaults.set(scope, forKey: Keys.cachedDeviceScope)
        }
        if prevScope != scope {
            objectWillChange.send()
        }
    }

    private func persistSnapshotMetadataAndCache(
        _ snap: OverviewSnapshot,
        ip: String,
        persistSnapshot: Bool,
        forceSnapshotFlush: Bool = false
    ) {
        let cardsRaw = snap.supportedCards.map(\.rawValue)
        if cardsRaw != lastPersistedSupportedCardsRaw {
            defaults.set(cardsRaw, forKey: Keys.supportedCards)
            lastPersistedSupportedCardsRaw = cardsRaw
        }
        let schemeRaw = snap.simSlotScheme.rawValue
        if schemeRaw != lastPersistedSimSlotSchemeRaw {
            defaults.set(schemeRaw, forKey: Keys.simSlotScheme)
            lastPersistedSimSlotSchemeRaw = schemeRaw
        }
        guard persistSnapshot else { return }

        var cacheable = snap
        cacheable.downloadMbps = nil
        cacheable.uploadMbps = nil
        if cacheable == lastPersistedCachedSnapshot && ip == lastPersistedCachedSnapshotIP {
            pendingCachedSnapshotToFlush = nil
            return
        }

        let structuralChanged: Bool = {
            guard let prev = lastPersistedCachedSnapshot, ip == lastPersistedCachedSnapshotIP else {
                return true
            }
            return prev.deviceTitle != cacheable.deviceTitle
                || prev.modelName != cacheable.modelName
                || prev.deviceFamily != cacheable.deviceFamily
                || prev.deviceDisplayName != cacheable.deviceDisplayName
                || prev.firmwareVersion != cacheable.firmwareVersion
                || prev.crVersion != cacheable.crVersion
                || prev.hardwareVersion != cacheable.hardwareVersion
                || prev.carrierName != cacheable.carrierName
                || prev.networkBadge != cacheable.networkBadge
                || prev.isConnected != cacheable.isConnected
                || prev.pppStatusText != cacheable.pppStatusText
                || prev.activeSim != cacheable.activeSim
                || prev.simSlotScheme != cacheable.simSlotScheme
                || prev.supportedCards != cacheable.supportedCards
                || prev.writeSupportTier != cacheable.writeSupportTier
                || prev.requiresAuthForRead != cacheable.requiresAuthForRead
                || prev.isLockedAwaitingReadPassword != cacheable.isLockedAwaitingReadPassword
                || (prev.batteryPercent != nil) != (cacheable.batteryPercent != nil)
        }()

        let now = nowProvider()
        let intervalElapsed = lastCachedSnapshotPersistedAt.map {
            abs(now.timeIntervalSince($0)) >= Self.cachedSnapshotCoalesceInterval
        } ?? true

        if forceSnapshotFlush || structuralChanged || intervalElapsed {
            if let encoded = try? jsonEncoder.encode(cacheable) {
                defaults.set(encoded, forKey: Keys.cachedSnapshot)
                defaults.set(ip, forKey: Keys.cachedSnapshotIP)
                lastPersistedCachedSnapshot = cacheable
                lastPersistedCachedSnapshotIP = ip
                lastCachedSnapshotPersistedAt = now
                pendingCachedSnapshotToFlush = nil
            }
        } else {
            pendingCachedSnapshotToFlush = (cacheable, ip)
        }
    }

    /// Flushes any coalesced snapshot cache or idle traffic-ledger timestamp update to `UserDefaults`.
    public func flushPendingPersistence() {
        let now = nowProvider()
        if let pending = pendingCachedSnapshotToFlush {
            if pending.snapshot != lastPersistedCachedSnapshot || pending.ip != lastPersistedCachedSnapshotIP,
               let encoded = try? jsonEncoder.encode(pending.snapshot) {
                defaults.set(encoded, forKey: Keys.cachedSnapshot)
                defaults.set(pending.ip, forKey: Keys.cachedSnapshotIP)
                lastPersistedCachedSnapshot = pending.snapshot
                lastPersistedCachedSnapshotIP = pending.ip
                lastCachedSnapshotPersistedAt = now
            }
            pendingCachedSnapshotToFlush = nil
        }
        ledgerStore.flushIfNeeded(now: now)
    }

    private func refreshLocalIdentityInBackground() {
        localIdentityRefreshTask?.cancel()
        localIdentityRefreshTask = Task { [weak self] in
            let identity = await Task.detached(priority: .utility) {
                LocalNetworkInspector.activeIdentity()
            }.value
            guard !Task.isCancelled, let self else { return }
            self.cachedLocalIdentity = identity
        }
    }

    // MARK: - Lifecycle & Zero-Packet Network Monitoring

    public func startMonitoring() {
        let routers = routeMonitor.activeRouterIPs()
        lastObservedRouterIPs = routers
        let reachable = routeMonitor.checkReachable(gatewayIP: gatewayIP, knownActiveRouters: routers)
        if isOnTargetNetwork != reachable {
            isOnTargetNetwork = reachable
        }
        refreshLocalIdentityInBackground()

        routeMonitor.onNetworkChange = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleNetworkEnvironmentChange()
            }
        }
        routeMonitor.onWillSleep = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isSystemSleeping = true
                self.sessionEpoch &+= 1
                self.isForeignGatewayInCurrentEpoch = false
                self.consecutiveBackgroundFailures = 0
                self.lastActiveCellRadio = nil
                self.disarmBackgroundSampling(cancelInFlight: true)
                self.flushPendingPersistence()
                await self.routerClient.resetSession()
            }
        }
        routeMonitor.onSleepOrWake = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isSystemSleeping = false
                self.sessionEpoch &+= 1
                self.isForeignGatewayInCurrentEpoch = false
                self.consecutiveBackgroundFailures = 0
                self.lastActiveCellRadio = nil
                if self.hasPollFailedInCurrentEpoch {
                    self.hasPollFailedInCurrentEpoch = false
                }
                let routers = self.routeMonitor.activeRouterIPs()
                self.lastObservedRouterIPs = routers
                let reachable = self.routeMonitor.checkReachable(gatewayIP: self.gatewayIP, knownActiveRouters: routers)
                if self.isOnTargetNetwork != reachable {
                    self.isOnTargetNetwork = reachable
                }
                self.refreshLocalIdentityInBackground()
                await self.routerClient.resetSession()
                if self.isPopoverOpen {
                    await self.refreshNow()
                } else {
                    self.reconcileBackgroundSamplingSchedule(triggerInitialSettleSample: true)
                }
                self.triggerAutoUpdateCheckIfDue()
            }
        }
        routeMonitor.start()
        installCalendarAndTimeZoneObserversIfNeeded()

        if ProcessInfo.processInfo.environment["MIFIBAR_SMOKE_EXIT_AFTER"] == nil {
            startPeriodicAutoUpdateScheduleIfNeeded()
            triggerAutoUpdateCheckIfDue()
        }
        reconcileBackgroundSamplingSchedule(triggerInitialSettleSample: true)
    }

    public func stopMonitoring() {
        flushPendingPersistence()
        disarmBackgroundSampling(cancelInFlight: true)
        pollLoopTask?.cancel()
        pollLoopTask = nil
        inFlightPollTask?.cancel()
        inFlightPollTask = nil
        activeTabDetailTask?.cancel()
        activeTabDetailTask = nil
        toastDismissTask?.cancel()
        toastDismissTask = nil
        graceTimerTask?.cancel()
        graceTimerTask = nil
        updateActionTask?.cancel()
        updateActionTask = nil
        autoUpdateCheckTask?.cancel()
        autoUpdateCheckTask = nil
        periodicUpdateLoopTask?.cancel()
        periodicUpdateLoopTask = nil
        localIdentityRefreshTask?.cancel()
        localIdentityRefreshTask = nil
        teardownBag.teardownAll()
    }

    private func handleNetworkEnvironmentChange() {
        let currentRouters = routeMonitor.activeRouterIPs()
        let reachable = routeMonitor.checkReachable(gatewayIP: gatewayIP, knownActiveRouters: currentRouters)
        let routeChanged = (reachable != isOnTargetNetwork) || (currentRouters != lastObservedRouterIPs)
        guard routeChanged else { return }

        lastObservedRouterIPs = currentRouters
        refreshLocalIdentityInBackground()
        if hasPollFailedInCurrentEpoch {
            hasPollFailedInCurrentEpoch = false
        }
        isForeignGatewayInCurrentEpoch = false
        consecutiveBackgroundFailures = 0
        if !isWriteBusy {
            sessionEpoch &+= 1
            lastActiveCellRadio = nil
            Task { await routerClient.resetSession() }
        }

        if reachable {
            cancelGracePeriod()
            if !isOnTargetNetwork {
                isOnTargetNetwork = true
            }
            if isPopoverOpen {
                Task { await refreshNow() }
            } else {
                reconcileBackgroundSamplingSchedule(triggerInitialSettleSample: true)
            }
        } else {
            disarmBackgroundSampling(cancelInFlight: true)
            if isOnTargetNetwork {
                // 10s debounce grace window on disconnect to prevent menu-bar flicker
                extendGracePeriod(seconds: 10.0)
            }
            if isOnTargetNetwork {
                isOnTargetNetwork = false
            }
            if isInitialBootstrapPending {
                isInitialBootstrapPending = false
            }
            if !isPopoverOpen {
                if isOnline {
                    isOnline = false
                }
            } else if !defaults.bool(forKey: Keys.gatewayManuallyPinned), !currentRouters.isEmpty {
                Task { await refreshNow() }
            }
        }
    }

    private func cancelGracePeriod() {
        graceTimerTask?.cancel()
        graceTimerTask = nil
        graceDeadline = .distantPast
        if isInGracePeriod {
            isInGracePeriod = false
        }
    }

    private func extendGracePeriod(seconds: TimeInterval) {
        let clamped = max(1.0, seconds)
        let candidateDeadline = Date().addingTimeInterval(clamped)
        if isInGracePeriod && candidateDeadline <= graceDeadline {
            return
        }
        graceTimerTask?.cancel()
        graceDeadline = candidateDeadline
        if !isInGracePeriod {
            isInGracePeriod = true
        }
        graceTimerTask = Task { [weak self] in
            let ns = UInt64(clamped * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            self.graceDeadline = .distantPast
            if self.isInGracePeriod {
                self.isInGracePeriod = false
            }
            // Zero-packet re-check after transient link bounce in case interface came back without a second key edge
            if !self.isOnTargetNetwork {
                let routers = self.routeMonitor.activeRouterIPs()
                if self.routeMonitor.checkReachable(gatewayIP: self.gatewayIP, knownActiveRouters: routers) {
                    self.lastObservedRouterIPs = routers
                    if self.hasPollFailedInCurrentEpoch {
                        self.hasPollFailedInCurrentEpoch = false
                    }
                    self.isForeignGatewayInCurrentEpoch = false
                    self.consecutiveBackgroundFailures = 0
                    self.isOnTargetNetwork = true
                    self.refreshLocalIdentityInBackground()
                    self.reconcileBackgroundSamplingSchedule(triggerInitialSettleSample: true)
                }
            }
        }
    }

    // MARK: - Background Traffic & Signal Sampling (Single-IP, Zero-Auth, Midnight-Exact)

    private var hasPriorRouterHistory: Bool {
        snapshot != nil
            || defaults.string(forKey: Keys.cachedSnapshotIP) != nil
            || ledgerStore.recordedLastActiveSim != nil
            || defaults.bool(forKey: Keys.gatewayManuallyPinned)
    }

    private var canScheduleBackgroundSampling: Bool {
        backgroundSampling.isEnabled
            && !isSystemSleeping
            && !isPopoverOpen
            && isOnTargetNetwork
            && !isForeignGatewayInCurrentEpoch
            && hasPriorRouterHistory
            && snapshot?.requiresAuthForRead != true
    }

    /// Computes the next upcoming `23:59:55` (pre-midnight tail checkpoint) or `00:00:02` (post-midnight rollover anchor)
    /// in `calendar`'s local civil time.
    public static func nextMidnightBoundarySampleDate(
        after referenceDate: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        let todayStart = calendar.startOfDay(for: referenceDate)
        let postMidnightToday = todayStart.addingTimeInterval(2.0)
        if referenceDate < postMidnightToday {
            return postMidnightToday
        }
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart)
            ?? todayStart.addingTimeInterval(86_400.0)
        let preMidnightTonight = tomorrowStart.addingTimeInterval(-5.0)
        if referenceDate < preMidnightTonight {
            return preMidnightTonight
        }
        return tomorrowStart.addingTimeInterval(2.0)
    }

    private func installCalendarAndTimeZoneObserversIfNeeded() {
        guard backgroundSampling.isEnabled, calendarOrZoneTokenBag.tokens.isEmpty else { return }
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            .NSSystemTimeZoneDidChange,
            .NSSystemClockDidChange
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.canScheduleBackgroundSampling else { return }
                    self.armMidnightBoundaryTimer(after: self.nowProvider())
                }
            }
            calendarOrZoneTokenBag.tokens.append(token)
        }
    }

    private func cancelActiveBackgroundSampleRequests() {
        backgroundSettleTask?.cancel()
        backgroundSettleTask = nil
        backgroundDropConfirmTask?.cancel()
        backgroundDropConfirmTask = nil
        backgroundSampleInFlightTask?.cancel()
        backgroundSampleInFlightTask = nil
    }

    private func disarmBackgroundSampling(cancelInFlight: Bool) {
        backgroundPeriodicTimer?.cancel()
        backgroundPeriodicTimer = nil
        backgroundMidnightTimer?.cancel()
        backgroundMidnightTimer = nil
        backgroundSettleTask?.cancel()
        backgroundSettleTask = nil
        backgroundDropConfirmTask?.cancel()
        backgroundDropConfirmTask = nil
        if cancelInFlight {
            backgroundSampleInFlightTask?.cancel()
            backgroundSampleInFlightTask = nil
        }
    }

    private func reconcileBackgroundSamplingSchedule(triggerInitialSettleSample: Bool) {
        guard canScheduleBackgroundSampling else {
            disarmBackgroundSampling(cancelInFlight: false)
            return
        }

        if backgroundPeriodicTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            let interval = backgroundSampling.periodicInterval
            timer.schedule(
                deadline: .now() + interval,
                repeating: interval,
                leeway: .seconds(backgroundSampling.periodicLeewaySeconds)
            )
            timer.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.performBackgroundTrafficSample()
                }
            }
            timer.resume()
            backgroundPeriodicTimer = timer
        }

        if backgroundMidnightTimer == nil {
            armMidnightBoundaryTimer(after: nowProvider())
        }

        if triggerInitialSettleSample {
            backgroundSettleTask?.cancel()
            let delayNs = backgroundSampling.settleDelayNanoseconds
            backgroundSettleTask = Task { @MainActor [weak self] in
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                }
                guard !Task.isCancelled, let self else { return }
                await self.performBackgroundTrafficSample()
            }
        }
    }

    private func armMidnightBoundaryTimer(after referenceDate: Date) {
        backgroundMidnightTimer?.cancel()
        backgroundMidnightTimer = nil
        guard canScheduleBackgroundSampling else { return }

        let targetDate = Self.nextMidnightBoundarySampleDate(after: referenceDate)
        let secondsFromWallNow = targetDate.timeIntervalSince(nowProvider())
        var ts = timespec(tv_sec: 0, tv_nsec: 0)
        clock_gettime(CLOCK_REALTIME, &ts)
        let wallDeadline = DispatchWallTime(timespec: ts) + max(0.05, secondsFromWallNow)

        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(wallDeadline: wallDeadline, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let nowBefore = self.nowProvider()
                if nowBefore < targetDate {
                    // System clock stepped backward via NTP before `targetDate` was reached; re-arm without skipping `targetDate`
                    self.armMidnightBoundaryTimer(after: nowBefore)
                    return
                }
                await self.performBackgroundTrafficSample(waitForInFlight: true)
                let intendedNext = Self.nextMidnightBoundarySampleDate(after: targetDate.addingTimeInterval(0.5))
                let nowAfter = self.nowProvider()
                if nowAfter >= intendedNext && nowAfter.timeIntervalSince(intendedNext) < 25.0 {
                    // Pre-midnight `23:59:55` sample took >7s and finished just past `00:00:02`; capture rollover anchor immediately
                    await self.performBackgroundTrafficSample(waitForInFlight: true)
                    let afterRollover = max(self.nowProvider(), intendedNext.addingTimeInterval(0.5))
                    self.armMidnightBoundaryTimer(after: afterRollover)
                } else {
                    let nextRef = max(nowAfter, targetDate.addingTimeInterval(0.5))
                    self.armMidnightBoundaryTimer(after: nextRef)
                }
            }
        }
        timer.resume()
        backgroundMidnightTimer = timer
    }

    private func scheduleBackgroundDropConfirmationIfNeeded() {
        guard canScheduleBackgroundSampling, backgroundDropConfirmTask == nil else { return }
        let delayNs = backgroundSampling.dropConfirmDelayNanoseconds
        backgroundDropConfirmTask = Task { @MainActor [weak self] in
            defer { self?.backgroundDropConfirmTask = nil }
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            await self.performBackgroundTrafficSample()
        }
    }

    /// Performs a single-IP unauthenticated `fetchOverview` sample in the background (`0` detail GETs, `0` `LOGIN`),
    /// keeping the local traffic ledger and 4-bar signal icon accurate across midnight, billing rollovers, reboots, and smart-switches.
    public func performBackgroundTrafficSample(waitForInFlight: Bool = false) async {
        if waitForInFlight, let existing = backgroundSampleInFlightTask {
            await existing.value
        }
        guard !isSystemSleeping,
              !isPopoverOpen,
              !isWriteBusy,
              switchingTargetSim == nil,
              inFlightPollTask == nil,
              backgroundSampleInFlightTask == nil,
              isOnTargetNetwork,
              !isForeignGatewayInCurrentEpoch,
              hasPriorRouterHistory else {
            return
        }
        guard routeMonitor.checkReachable(gatewayIP: gatewayIP) else {
            return
        }

        let epoch = sessionEpoch
        let ip = gatewayIP
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let parsed = try await self.routerClient.fetchOverview(ip: ip, allowSessionAuth: false)
                guard epoch == self.sessionEpoch,
                      ip == self.gatewayIP,
                      !self.isSystemSleeping,
                      !self.isPopoverOpen,
                      !self.isWriteBusy,
                      self.switchingTargetSim == nil,
                      !Task.isCancelled else {
                    return
                }

                // Never run background periodic sampling on session-authenticated models (`F40` / `MU3650`)
                // so a closed popover never logs in behind the user's browser Web UI.
                if parsed.snapshot.requiresAuthForRead {
                    if self.snapshot == nil {
                        self.snapshot = parsed.snapshot
                    } else if self.snapshot?.requiresAuthForRead != true {
                        self.snapshot?.requiresAuthForRead = true
                    }
                    self.persistSnapshotMetadataAndCache(parsed.snapshot, ip: ip, persistSnapshot: false)
                    self.disarmBackgroundSampling(cancelInFlight: false)
                    return
                }

                var mergedSnap = self.mergeSameCellIdleRadio(
                    snapshot: parsed.snapshot,
                    cellIdentity: parsed.radioCellIdentity
                )
                mergedSnap.downloadMbps = nil
                mergedSnap.uploadMbps = nil

                let now = self.nowProvider()
                self.syncLedgerDeviceScope(for: mergedSnap, ip: ip)
                let prevLedgerRevision = self.ledgerStore.stateRevision
                self.ledgerStore.ingestReading(
                    sim: mergedSnap.activeSim,
                    iccid: parsed.simIccid,
                    modemMainState: parsed.modemMainState,
                    isSwitchingSim: false,
                    rxBytes: parsed.rxBytes,
                    txBytes: parsed.txBytes,
                    monthlyTimeSeconds: parsed.monthlyTimeSeconds,
                    scheme: mergedSnap.simSlotScheme,
                    now: now
                )
                // Always flush background checkpoints (especially 23:59:55 / 00:00:02 midnight boundaries) immediately
                self.ledgerStore.flushIfNeeded(now: now)
                let ledgerChanged = (self.ledgerStore.stateRevision != prevLedgerRevision)

                self.consecutiveBackgroundFailures = 0
                self.isForeignGatewayInCurrentEpoch = false
                if self.hasPollFailedInCurrentEpoch {
                    self.hasPollFailedInCurrentEpoch = false
                }
                if !self.isOnline {
                    self.isOnline = true
                }
                if !self.isOnTargetNetwork {
                    self.isOnTargetNetwork = true
                }
                if self.snapshot != mergedSnap {
                    self.snapshot = mergedSnap
                } else if ledgerChanged {
                    self.objectWillChange.send()
                }
                self.lastRawStations = parsed.rawStations
                self.lastUserIpAddr = parsed.userIpAddr

                self.persistSnapshotMetadataAndCache(
                    mergedSnap,
                    ip: ip,
                    persistSnapshot: true,
                    forceSnapshotFlush: true
                )

                if self.ledgerStore.hasPendingDropConfirmation(for: mergedSnap.activeSim, scheme: mergedSnap.simSlotScheme) {
                    self.scheduleBackgroundDropConfirmationIfNeeded()
                }
            } catch {
                let isCancelled = Task.isCancelled
                    || (error is CancellationError)
                    || ((error as? URLError)?.code == .cancelled)
                guard epoch == self.sessionEpoch,
                      ip == self.gatewayIP,
                      !self.isPopoverOpen,
                      !isCancelled else {
                    return
                }

                switch error {
                case RouterClientError.notF50Pro,
                     RouterClientError.redirectBlocked,
                     RouterClientError.httpStatus,
                     RouterClientError.invalidGatewayIP:
                    self.isForeignGatewayInCurrentEpoch = true
                    if !self.hasPollFailedInCurrentEpoch {
                        self.hasPollFailedInCurrentEpoch = true
                    }
                    if self.isOnline {
                        self.isOnline = false
                    }
                    self.lastActiveCellRadio = nil
                    self.disarmBackgroundSampling(cancelInFlight: false)
                default:
                    self.consecutiveBackgroundFailures += 1
                    if self.consecutiveBackgroundFailures >= 2 {
                        if !self.hasPollFailedInCurrentEpoch {
                            self.hasPollFailedInCurrentEpoch = true
                        }
                        if self.isOnline {
                            self.isOnline = false
                        }
                        self.lastActiveCellRadio = nil
                    }
                }
            }
        }
        backgroundSampleInFlightTask = task
        await task.value
        if backgroundSampleInFlightTask == task {
            backgroundSampleInFlightTask = nil
        }
    }

    public func popoverDidOpen() {
        guard !isPopoverOpen else { return }
        isPopoverOpen = true
        shouldClearReadAuthLatchOnNextPoll = true
        disarmBackgroundSampling(cancelInFlight: true)
        lastSyncedSmsEpoch = nil
        syncLaunchAtLoginFromSystem()
        refreshLocalIdentityInBackground()
        let reachable = routeMonitor.checkReachable(gatewayIP: gatewayIP)
        if isOnTargetNetwork != reachable {
            isOnTargetNetwork = reachable
        }

        if var snap = snapshot, (snap.downloadMbps != nil || snap.uploadMbps != nil) {
            snap.downloadMbps = nil
            snap.uploadMbps = nil
            snapshot = snap
        }
        if !isOnline {
            let bootstrap = isOnTargetNetwork && snapshot != nil && !hasPollFailedInCurrentEpoch
            if isInitialBootstrapPending != bootstrap {
                isInitialBootstrapPending = bootstrap
            }
            if !isConnecting {
                isConnecting = true
            }
        } else if isInitialBootstrapPending {
            isInitialBootstrapPending = false
        }

        startOpenPopoverPolling()
        triggerAutoUpdateCheckIfDue()
    }

    public func popoverDidClose() {
        if isPopoverOpen {
            isPopoverOpen = false
        }
        if isConnecting {
            isConnecting = false
        }
        if isInitialBootstrapPending {
            isInitialBootstrapPending = false
        }
        popoverCloseGeneration &+= 1
        pollLoopTask?.cancel()
        pollLoopTask = nil
        if !inFlightPollIsPostWrite {
            inFlightPollTask?.cancel()
            inFlightPollTask = nil
            inFlightPollIncludesDetails = false
        }
        activeTabDetailTask?.cancel()
        activeTabDetailTask = nil

        if !isOnTargetNetwork && switchingTargetSim == nil && !isWriteBusy {
            if isOnline {
                isOnline = false
            }
        }

        if var snap = snapshot, (snap.downloadMbps != nil || snap.uploadMbps != nil) {
            snap.downloadMbps = nil
            snap.uploadMbps = nil
            snapshot = snap
        }
        flushPendingPersistence()
        reconcileBackgroundSamplingSchedule(triggerInitialSettleSample: false)
        if ledgerStore.hasPendingDropConfirmation(for: snapshot?.activeSim, scheme: currentSimSlotScheme) {
            scheduleBackgroundDropConfirmationIfNeeded()
        }
    }

    private func startOpenPopoverPolling() {
        pollLoopTask?.cancel()
        pollLoopTask = Task { [weak self] in
            var tickIndex = 0
            while !Task.isCancelled {
                let shouldContinue: Bool = await {
                    guard let self, self.isPopoverOpen else { return false }
                    if !self.isWriteBusy {
                        let fetchAllDetails = (tickIndex % 2 == 0)
                        await self.performPollCycle(includeTabDetails: fetchAllDetails, supersedeInFlight: false)
                    }
                    return self.isPopoverOpen
                }()
                guard shouldContinue, !Task.isCancelled else { break }
                tickIndex &+= 1
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            }
        }
    }

    public func refreshNow() async {
        lastSyncedSmsEpoch = nil
        shouldClearReadAuthLatchOnNextPoll = false
        await routerClient.clearReadAuthLatch(for: gatewayIP)
        await performPollCycle(includeTabDetails: true, supersedeInFlight: false)
    }

    private func refreshAfterWrite(includeTabDetails: Bool) async {
        lastSyncedSmsEpoch = nil
        await performPollCycle(includeTabDetails: includeTabDetails, supersedeInFlight: true)
    }

    private func performPollCycle(includeTabDetails: Bool, supersedeInFlight: Bool) async {
        if !supersedeInFlight && isWriteBusy {
            return
        }
        if supersedeInFlight {
            inFlightPollTask?.cancel()
            inFlightPollTask = nil
            inFlightPollIncludesDetails = false
            inFlightPollIsPostWrite = false
            overviewRequestSeq &+= 1
            lastAppliedOverviewSeq = overviewRequestSeq
        } else if let existing = inFlightPollTask {
            let existingHadDetails = inFlightPollIncludesDetails
            let epochAtWait = sessionEpoch
            let closeGenAtWait = popoverCloseGeneration
            await existing.value
            if includeTabDetails,
               !existingHadDetails,
               !isWriteBusy,
               isOnline,
               epochAtWait == sessionEpoch,
               closeGenAtWait == popoverCloseGeneration,
               !Task.isCancelled {
                await syncPollDetails(
                    ip: gatewayIP,
                    rawStations: lastRawStations,
                    userIpAddr: lastUserIpAddr,
                    unreadSmsCount: snapshot?.unreadSmsCount ?? 0,
                    includeTabDetails: true,
                    isPostWrite: false,
                    epoch: epochAtWait,
                    closeGen: closeGenAtWait
                )
            }
            return
        }

        overviewRequestSeq &+= 1
        let reqSeq = overviewRequestSeq
        let closeGen = popoverCloseGeneration
        inFlightPollIncludesDetails = includeTabDetails
        inFlightPollIsPostWrite = supersedeInFlight

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeSinglePollCycle(
                includeTabDetails: includeTabDetails,
                isPostWrite: supersedeInFlight,
                reqSeq: reqSeq,
                closeGen: closeGen
            )
        }
        inFlightPollTask = task
        await task.value
        if inFlightPollTask == task {
            inFlightPollTask = nil
            inFlightPollIncludesDetails = false
            inFlightPollIsPostWrite = false
        }
    }

    private func executeSinglePollCycle(
        includeTabDetails: Bool,
        isPostWrite: Bool,
        reqSeq: UInt64,
        closeGen: UInt64
    ) async {
        let epoch = sessionEpoch
        var ip = gatewayIP
        if !isOnline && !isConnecting {
            isConnecting = true
        }

        if shouldClearReadAuthLatchOnNextPoll {
            shouldClearReadAuthLatchOnNextPoll = false
            await routerClient.clearReadAuthLatch(for: ip, resetKeychainDenial: false)
        }

        do {
            let parsed = try await fetchOverviewWithAutoDiscoveryIfNeeded(initialIP: ip, epoch: epoch)
            ip = parsed.resolvedIP
            guard epoch == sessionEpoch,
                  ip == gatewayIP,
                  (isPostWrite || closeGen == popoverCloseGeneration),
                  !Task.isCancelled,
                  reqSeq > lastAppliedOverviewSeq else {
                if !isPopoverOpen {
                    if isConnecting { isConnecting = false }
                    if isInitialBootstrapPending { isInitialBootstrapPending = false }
                }
                return
            }
            lastAppliedOverviewSeq = reqSeq

            var mergedSnap = mergeSameCellIdleRadio(
                snapshot: parsed.result.snapshot,
                cellIdentity: parsed.result.radioCellIdentity
            )
            if !isPopoverOpen {
                mergedSnap.downloadMbps = nil
                mergedSnap.uploadMbps = nil
            }

            // Update local anti-reset traffic ledger before publishing `snapshot`
            let now = nowProvider()
            syncLedgerDeviceScope(for: mergedSnap, ip: ip)
            let prevLedgerRevision = ledgerStore.stateRevision
            ledgerStore.ingestReading(
                sim: mergedSnap.activeSim,
                iccid: parsed.result.simIccid,
                modemMainState: parsed.result.modemMainState,
                isSwitchingSim: switchingTargetSim != nil,
                rxBytes: parsed.result.rxBytes,
                txBytes: parsed.result.txBytes,
                monthlyTimeSeconds: parsed.result.monthlyTimeSeconds,
                scheme: mergedSnap.simSlotScheme,
                now: now
            )
            let ledgerChanged = (ledgerStore.stateRevision != prevLedgerRevision)

            if isConnecting { isConnecting = false }
            if isInitialBootstrapPending { isInitialBootstrapPending = false }
            if hasPollFailedInCurrentEpoch { hasPollFailedInCurrentEpoch = false }
            isForeignGatewayInCurrentEpoch = false
            consecutiveBackgroundFailures = 0
            if !isOnline { isOnline = true }
            if !isOnTargetNetwork { isOnTargetNetwork = true }
            if snapshot != mergedSnap {
                snapshot = mergedSnap
            } else if ledgerChanged {
                objectWillChange.send()
            }
            if !supportsSimSwitching && selectedTab == .sim {
                selectedTab = .overview
            }
            lastRawStations = parsed.result.rawStations
            lastUserIpAddr = parsed.result.userIpAddr

            // Cache snapshot & hardware-supported SIM slots (coalesced to avoid 2.5s `UserDefaults` write storms)
            persistSnapshotMetadataAndCache(
                mergedSnap,
                ip: ip,
                persistSnapshot: true,
                forceSnapshotFlush: !isPopoverOpen
            )
            if !isPopoverOpen {
                ledgerStore.flushIfNeeded(now: now)
                reconcileBackgroundSamplingSchedule(triggerInitialSettleSample: false)
            }

            if closeGen == popoverCloseGeneration {
                await syncPollDetails(
                    ip: ip,
                    rawStations: parsed.result.rawStations,
                    userIpAddr: parsed.result.userIpAddr,
                    unreadSmsCount: mergedSnap.unreadSmsCount,
                    includeTabDetails: includeTabDetails,
                    isPostWrite: isPostWrite,
                    epoch: epoch,
                    closeGen: closeGen
                )
            }
        } catch {
            let isCancelled = Task.isCancelled
                || (error is CancellationError)
                || ((error as? URLError)?.code == .cancelled)
            guard epoch == sessionEpoch,
                  (isPostWrite || closeGen == popoverCloseGeneration),
                  reqSeq > lastAppliedOverviewSeq,
                  !isCancelled else {
                if !isPopoverOpen {
                    if isConnecting { isConnecting = false }
                    if isInitialBootstrapPending { isInitialBootstrapPending = false }
                }
                return
            }
            if isConnecting { isConnecting = false }
            if isInitialBootstrapPending { isInitialBootstrapPending = false }
            // During active SIM switch (~15-30s), brief poll hiccups are expected; don't drop UI to offline screen
            if switchingTargetSim == nil {
                if !hasPollFailedInCurrentEpoch { hasPollFailedInCurrentEpoch = true }
                if isOnline { isOnline = false }
                lastActiveCellRadio = nil
                switch error {
                case RouterClientError.notF50Pro,
                     RouterClientError.redirectBlocked,
                     RouterClientError.httpStatus,
                     RouterClientError.invalidGatewayIP:
                    isForeignGatewayInCurrentEpoch = true
                    disarmBackgroundSampling(cancelInFlight: false)
                default:
                    break
                }
            }
        }
    }

    private func syncPollDetails(
        ip: String,
        rawStations: [RawStationEntry],
        userIpAddr: String,
        unreadSmsCount: Int,
        includeTabDetails: Bool,
        isPostWrite: Bool,
        epoch: UInt64,
        closeGen: UInt64
    ) async {
        let isMU3353 = (snapshot.map(Self.isMU3353Snapshot) == true)
        let isMU3353ReadLocked = (isMU3353 && (snapshot?.readAuthErrorMessage?.isEmpty == false))
        guard epoch == sessionEpoch,
              closeGen == popoverCloseGeneration,
              (isPostWrite || !isWriteBusy),
              snapshot?.isLockedAwaitingReadPassword != true,
              !isMU3353ReadLocked,
              !Task.isCancelled else { return }

        // Reuse cached local network identity off MainActor (refreshed on network change, wake, and popover open)
        let localId: LocalNetworkIdentity
        if let cached = cachedLocalIdentity {
            localId = cached
        } else {
            let fresh = await Task.detached(priority: .utility) {
                LocalNetworkInspector.activeIdentity()
            }.value
            guard epoch == sessionEpoch, closeGen == popoverCloseGeneration, !Task.isCancelled else { return }
            cachedLocalIdentity = fresh
            localId = fresh
        }

        // Always update quick device count from `station_list` on Overview; fetch full ACL/SMS when needed.
        // On `MU3353`, `multi_data=1` overview never embeds `station_list` (`rawStations` is empty), so fetch standalone
        // `station_list`/`lan_station_list` on `includeTabDetails` ticks and never wipe `onlineDevices` on odd ticks.
        let shouldFetchDevices = (selectedTab == .devices)
            || (includeTabDetails && (onlineDevices.isEmpty || (isMU3353 && rawStations.isEmpty)))
        if shouldFetchDevices {
            if let devResult = try? await routerClient.fetchDevicesAndAcl(
                ip: ip,
                rawStations: rawStations,
                userIpAddr: userIpAddr,
                localIdentity: localId
            ), epoch == sessionEpoch, closeGen == popoverCloseGeneration, !Task.isCancelled {
                if onlineDevices != devResult.online {
                    onlineDevices = devResult.online
                }
                if blockedDevices != devResult.blocked {
                    blockedDevices = devResult.blocked
                }
                let nextAclMode = devResult.acl.aclMode.isEmpty ? "2" : devResult.acl.aclMode
                if aclMode != nextAclMode {
                    aclMode = nextAclMode
                }
                let activeBlockedMacs = nextAclMode == "2" ? Set(devResult.blocked.map(\.wireMac)) : Set<String>()
                lastDerivedDevicesInputs = DerivedDevicesInputs(
                    stations: rawStations,
                    userIpAddr: userIpAddr,
                    aclMode: nextAclMode,
                    blockedMacs: activeBlockedMacs,
                    localIdentity: localId
                )
            }
        } else if !(isMU3353 && rawStations.isEmpty) {
            // Keep online device count fresh from overview's `station_list` without extra requests
            let activeBlockedMacs = aclMode == "2" ? Set(blockedDevices.map(\.wireMac)) : Set<String>()
            let derivedInputs = DerivedDevicesInputs(
                stations: rawStations,
                userIpAddr: userIpAddr,
                aclMode: aclMode,
                blockedMacs: activeBlockedMacs,
                localIdentity: localId
            )
            if derivedInputs != lastDerivedDevicesInputs {
                let updated = TelemetryParser.parseConnectedDevices(
                    stations: rawStations,
                    hostNameOverrides: Dictionary(uniqueKeysWithValues: onlineDevices.map { ($0.wireMac, $0.name) }),
                    userIpAddr: userIpAddr,
                    localIPv4s: localId.ipv4Addresses,
                    localMacsLower: localId.macAddressesLower
                ).filter { $0.isSelf || !activeBlockedMacs.contains($0.wireMac) }
                lastDerivedDevicesInputs = derivedInputs
                if onlineDevices != updated {
                    onlineDevices = updated
                }
            }
        }

        guard epoch == sessionEpoch, closeGen == popoverCloseGeneration, !Task.isCancelled else { return }

        let localUnreadCount = smsItems.reduce(into: 0) { count, item in
            if item.tag == .unread { count += 1 }
        }
        let smsNeedsSync = (smsItems.isEmpty && unreadSmsCount > 0)
            || (!smsItems.isEmpty && localUnreadCount != unreadSmsCount)
            || (lastSyncedSmsEpoch != epoch)
        if selectedTab == .sms || (includeTabDetails && smsNeedsSync) {
            if let smsResult = try? await routerClient.fetchSmsAndCapacity(ip: ip),
               epoch == sessionEpoch,
               closeGen == popoverCloseGeneration,
               !Task.isCancelled {
                lastSyncedSmsEpoch = epoch
                if smsItems != smsResult.items {
                    smsItems = smsResult.items
                }
                if smsUsedCount != smsResult.used {
                    smsUsedCount = smsResult.used
                }
                if smsTotalCapacity != smsResult.total {
                    smsTotalCapacity = smsResult.total
                }
            }
        }
    }

    /// Probes `initialIP` first when it is reachable on an active subnet; if unreachable or not `MU3356` and the user
    /// has not manually pinned a custom IP in Settings, probes active physical/USB `SCDynamicStore` router IPs via
    /// unauthenticated `fetchOverview` and adopts the first verified ZTE gateway.
    private func fetchOverviewWithAutoDiscoveryIfNeeded(
        initialIP: String,
        epoch: UInt64
    ) async throws -> (resolvedIP: String, result: ParsedOverviewResult) {
        let isPinned = defaults.bool(forKey: Keys.gatewayManuallyPinned)
        if isPinned || switchingTargetSim != nil || isWriteBusy {
            let res = try await routerClient.fetchOverview(ip: initialIP)
            return (initialIP, res)
        }

        // Steady-state fast path: when already verified online on the active target network, probe `initialIP`
        // directly with 0 `SCDynamicStore` IPC and only fall back to active router discovery on failure.
        var fastPathError: Error?
        if isOnline && isOnTargetNetwork {
            do {
                let res = try await routerClient.fetchOverview(ip: initialIP)
                return (initialIP, res)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                fastPathError = error
            }
        }

        let candidates: [String] = {
            let activeRouters = routeMonitor.activeRouterIPs()
            let others = activeRouters.filter { $0 != initialIP }
            if fastPathError != nil {
                return others
            }
            guard !others.isEmpty else { return [initialIP] }
            if routeMonitor.checkReachable(gatewayIP: initialIP, knownActiveRouters: activeRouters) {
                return [initialIP] + others
            } else {
                // Skip waiting for an unreachable default subnet timeout when an active router gateway is present!
                return others + [initialIP]
            }
        }()

        var lastError: Error? = fastPathError
        for candidate in candidates {
            guard epoch == sessionEpoch else { throw CancellationError() }
            do {
                let res = try await routerClient.fetchOverview(ip: candidate)
                if candidate != self.gatewayIP, epoch == sessionEpoch {
                    resetGatewayRuntimeState()
                    await routerClient.resetSession(preservingIP: candidate)
                    guard epoch == sessionEpoch else { throw CancellationError() }
                    self.gatewayIP = candidate
                    defaults.set(candidate, forKey: Keys.gatewayIP)
                    let routers = routeMonitor.activeRouterIPs()
                    self.lastObservedRouterIPs = routers
                    self.isOnTargetNetwork = routeMonitor.checkReachable(gatewayIP: candidate, knownActiveRouters: routers)
                }
                return (candidate, res)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                lastError = error
            }
        }
        throw lastError ?? RouterClientError.networkFailure("无法连接 \(initialIP)")
    }

    private func resetGatewayRuntimeState() {
        if isOnline { isOnline = false }
        if isConnecting { isConnecting = false }
        if isInitialBootstrapPending { isInitialBootstrapPending = false }
        if hasPollFailedInCurrentEpoch { hasPollFailedInCurrentEpoch = false }
        isForeignGatewayInCurrentEpoch = false
        consecutiveBackgroundFailures = 0
        if snapshot != nil { snapshot = nil }
        if !onlineDevices.isEmpty { onlineDevices = [] }
        if !blockedDevices.isEmpty { blockedDevices = [] }
        if aclMode != "2" { aclMode = "2" }
        if !smsItems.isEmpty { smsItems = [] }
        if smsUsedCount != 0 { smsUsedCount = 0 }
        if smsTotalCapacity != 150 { smsTotalCapacity = 150 }
        lastSyncedSmsEpoch = nil
        lastRawStations = []
        lastUserIpAddr = ""
        lastActiveCellRadio = nil
        lastDerivedDevicesInputs = nil
        lastDeviceScopeContext = nil
        ledgerStore.setActiveDeviceScope(nil, canClaimLegacySlots: false)
    }

    private static func splitBandSummary(_ summary: String) -> (band: String?, bw: String?) {
        guard !summary.isEmpty, summary != "—" else { return (nil, nil) }
        let parts = summary.components(separatedBy: " · ")
        if parts.count == 2 {
            return (parts[0], parts[1])
        }
        return (summary, nil)
    }

    /// Extracts the base PCell (and NSA PSCell) band combo from `bandToken` without secondary CA SCells.
    private static func baseAnchorBandCombo(from bandToken: String?, primaryBand: String?) -> String? {
        guard let token = bandToken, !token.isEmpty else {
            return primaryBand
        }
        let parts = token.split(separator: "+").map(String.init)
        let firstLte = parts.first { $0.hasPrefix("B") }
        let firstNr = parts.first { $0.hasPrefix("N") }
        switch (firstLte, firstNr) {
        case let (lte?, nr?):
            return "\(lte)+\(nr)"
        case let (lte?, nil):
            return lte
        case let (nil, nr?):
            return nr
        case (nil, nil):
            return primaryBand ?? token
        }
    }

    /// Smooths out F50 Pro 5G RRC-Idle telemetry drops (`Nr_band_widths`, `Nr_pci`, `Nr_snr`, `nr_rsrq` -> `""`)
    /// strictly while camped on the exact same `(sim, badge, cellId, arfcn)`.
    /// Caches PCell bandwidth separately from transient CA SCell tokens so deactivated SCells never linger in RRC Idle.
    private func mergeSameCellIdleRadio(
        snapshot incoming: OverviewSnapshot,
        cellIdentity: String?
    ) -> OverviewSnapshot {
        guard let identity = cellIdentity, incoming.networkBadge != "无服务" else {
            lastActiveCellRadio = nil
            return incoming
        }

        let now = nowProvider()
        let (inBand, inBw) = Self.splitBandSummary(incoming.bandSummary)
        var merged = incoming

        if let cache = lastActiveCellRadio, cache.identity == identity {
            if merged.primaryBand == nil {
                merged.primaryBand = cache.primaryBand
            }
            if inBand == nil, let fallbackBand = cache.fallbackBandToken {
                if let bw = cache.bandwidthToken {
                    merged.bandSummary = "\(fallbackBand) · \(bw)"
                } else {
                    merged.bandSummary = fallbackBand
                }
            } else if let liveBand = inBand, inBw == nil, let bw = cache.bandwidthToken {
                merged.bandSummary = "\(liveBand) · \(bw)"
            }
            if merged.pciText == "PCI —" && cache.pciText != "PCI —" {
                merged.pciText = cache.pciText
            }
            if merged.qciLabel == nil, let cachedQci = cache.qciLabel {
                merged.qciLabel = cachedQci
            }
            if let modAt = cache.modulationCapturedAt,
               now.timeIntervalSince(modAt) <= 60.0 {
                if merged.compactModulationText == nil, let cachedMod = cache.compactModulationText {
                    merged.compactModulationText = cachedMod
                }
                if (merged.modulationSummary == "调制 —" || merged.modulationSummary.isEmpty),
                   let cachedSummary = cache.modulationSummary {
                    merged.modulationSummary = cachedSummary
                }
            }

            if merged.sinr == nil,
               let cachedSinr = cache.sinr,
               let capturedAt = cache.sinrCapturedAt,
               now.timeIntervalSince(capturedAt) <= 60.0 {
                let driftOk = (merged.rsrp == nil || cache.sinrRsrpAtCapture == nil)
                    || abs(merged.rsrp! - cache.sinrRsrpAtCapture!) <= 10.0
                if driftOk {
                    merged.sinr = cachedSinr
                    merged.sinrGrade = cache.sinrGrade
                }
            }

            if merged.rsrq == nil,
               let cachedRsrq = cache.rsrq,
               let capturedAt = cache.rsrqCapturedAt,
               now.timeIntervalSince(capturedAt) <= 60.0 {
                let driftOk = (merged.rsrp == nil || cache.rsrqRsrpAtCapture == nil)
                    || abs(merged.rsrp! - cache.rsrqRsrpAtCapture!) <= 10.0
                if driftOk {
                    merged.rsrq = cachedRsrq
                    merged.rsrqGrade = cache.rsrqGrade
                }
            }

            // Refresh cache fields independently from genuine live values only
            var updated = cache
            if let livePrimary = incoming.primaryBand {
                updated.primaryBand = livePrimary
            }
            if let anchorCombo = Self.baseAnchorBandCombo(from: inBand, primaryBand: incoming.primaryBand) {
                if incoming.networkBadge == "5G NSA",
                   !anchorCombo.contains("+"),
                   let prevCombo = cache.fallbackBandToken,
                   prevCombo.contains("+") {
                    updated.fallbackBandToken = prevCombo
                    if let prevPrimary = cache.primaryBand, prevPrimary.hasPrefix("N") {
                        updated.primaryBand = prevPrimary
                        merged.primaryBand = prevPrimary
                    }
                    if inBw == nil, let bw = cache.bandwidthToken {
                        merged.bandSummary = "\(prevCombo) · \(bw)"
                    } else if inBw == nil {
                        merged.bandSummary = prevCombo
                    }
                } else {
                    updated.fallbackBandToken = anchorCombo
                }
            }
            if let liveBw = inBw {
                updated.bandwidthToken = liveBw
            }
            if incoming.pciText != "PCI —" {
                updated.pciText = incoming.pciText
            }
            if let qci = incoming.qciLabel {
                updated.qciLabel = qci
            }
            if let mod = incoming.compactModulationText {
                updated.compactModulationText = mod
                updated.modulationSummary = incoming.modulationSummary
                updated.modulationCapturedAt = now
            }
            if let s = incoming.sinr {
                updated.sinr = s
                updated.sinrGrade = incoming.sinrGrade
                updated.sinrRsrpAtCapture = incoming.rsrp
                updated.sinrCapturedAt = now
            }
            if let q = incoming.rsrq {
                updated.rsrq = q
                updated.rsrqGrade = incoming.rsrqGrade
                updated.rsrqRsrpAtCapture = incoming.rsrp
                updated.rsrqCapturedAt = now
            }
            lastActiveCellRadio = updated
        } else {
            lastActiveCellRadio = ActiveCellRadioCache(
                identity: identity,
                primaryBand: incoming.primaryBand,
                fallbackBandToken: Self.baseAnchorBandCombo(from: inBand, primaryBand: incoming.primaryBand),
                bandwidthToken: inBw,
                pciText: incoming.pciText,
                qciLabel: incoming.qciLabel,
                modulationSummary: incoming.compactModulationText != nil ? incoming.modulationSummary : nil,
                compactModulationText: incoming.compactModulationText,
                modulationCapturedAt: incoming.compactModulationText != nil ? now : nil,
                sinr: incoming.sinr,
                sinrGrade: incoming.sinrGrade,
                sinrRsrpAtCapture: incoming.sinr != nil ? incoming.rsrp : nil,
                sinrCapturedAt: incoming.sinr != nil ? now : nil,
                rsrq: incoming.rsrq,
                rsrqGrade: incoming.rsrqGrade,
                rsrqRsrpAtCapture: incoming.rsrq != nil ? incoming.rsrp : nil,
                rsrqCapturedAt: incoming.rsrq != nil ? now : nil
            )
        }

        return merged
    }

    private func refreshActiveTabDetails() async {
        let isMU3353 = (snapshot.map(Self.isMU3353Snapshot) == true)
        let isMU3353ReadLocked = (isMU3353 && (snapshot?.readAuthErrorMessage?.isEmpty == false))
        guard isOnline,
              !isWriteBusy,
              snapshot?.isLockedAwaitingReadPassword != true,
              !isMU3353ReadLocked else { return }
        activeTabDetailTask?.cancel()
        let ip = gatewayIP
        let epoch = sessionEpoch
        let closeGen = popoverCloseGeneration
        let tab = selectedTab
        let stations = lastRawStations
        let userIp = lastUserIpAddr

        let task = Task { @MainActor [weak self] in
            guard let self,
                  self.isOnline,
                  !self.isWriteBusy,
                  self.snapshot?.isLockedAwaitingReadPassword != true,
                  !(self.snapshot.map(Self.isMU3353Snapshot) == true && self.snapshot?.readAuthErrorMessage?.isEmpty == false),
                  epoch == self.sessionEpoch,
                  closeGen == self.popoverCloseGeneration,
                  !Task.isCancelled else { return }
            switch tab {
            case .devices:
                let localId: LocalNetworkIdentity
                if let cached = self.cachedLocalIdentity {
                    localId = cached
                } else {
                    let fresh = await Task.detached(priority: .utility) {
                        LocalNetworkInspector.activeIdentity()
                    }.value
                    guard epoch == self.sessionEpoch,
                          closeGen == self.popoverCloseGeneration,
                          !Task.isCancelled else { return }
                    self.cachedLocalIdentity = fresh
                    localId = fresh
                }
                if let res = try? await self.routerClient.fetchDevicesAndAcl(
                    ip: ip,
                    rawStations: stations,
                    userIpAddr: userIp,
                    localIdentity: localId
                ), epoch == self.sessionEpoch, closeGen == self.popoverCloseGeneration, !Task.isCancelled {
                    if self.onlineDevices != res.online {
                        self.onlineDevices = res.online
                    }
                    if self.blockedDevices != res.blocked {
                        self.blockedDevices = res.blocked
                    }
                    let nextAclMode = res.acl.aclMode.isEmpty ? "2" : res.acl.aclMode
                    if self.aclMode != nextAclMode {
                        self.aclMode = nextAclMode
                    }
                    let activeBlockedMacs = nextAclMode == "2" ? Set(res.blocked.map(\.wireMac)) : Set<String>()
                    self.lastDerivedDevicesInputs = DerivedDevicesInputs(
                        stations: stations,
                        userIpAddr: userIp,
                        aclMode: nextAclMode,
                        blockedMacs: activeBlockedMacs,
                        localIdentity: localId
                    )
                }
            case .sms:
                if let res = try? await self.routerClient.fetchSmsAndCapacity(ip: ip),
                   epoch == self.sessionEpoch,
                   closeGen == self.popoverCloseGeneration,
                   !Task.isCancelled {
                    self.lastSyncedSmsEpoch = epoch
                    if self.smsItems != res.items {
                        self.smsItems = res.items
                    }
                    if self.smsUsedCount != res.used {
                        self.smsUsedCount = res.used
                    }
                    if self.smsTotalCapacity != res.total {
                        self.smsTotalCapacity = res.total
                    }
                }
            case .overview, .sim:
                break
            }
        }
        activeTabDetailTask = task
        await task.value
        if activeTabDetailTask == task {
            activeTabDetailTask = nil
        }
    }

    public func openWebAdmin() {
        guard GatewayIPValidator.isValidRFC1918(gatewayIP),
              let url = URL(string: "http://\(gatewayIP)") else {
            showToast("当前网关地址无效")
            return
        }
        NSWorkspace.shared.open(url)
    }

    public func showToast(
        _ message: String,
        openSettingsAction: Bool = false,
        durationSeconds: TimeInterval? = nil
    ) {
        toastDismissTask?.cancel()
        toastShowsOpenSettings = openSettingsAction
        toastText = message
        let seconds = max(1.0, durationSeconds ?? (openSettingsAction ? Self.actionToastDuration : Self.defaultToastDuration))
        lastToastDurationSeconds = seconds
        let ns = UInt64(seconds * 1_000_000_000)
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            self?.toastText = nil
            self?.toastShowsOpenSettings = false
        }
    }

    public func clearConnectionFeedback() {
        connectionFeedbackText = nil
        connectionFeedbackIsError = false
    }

    // MARK: - Appearance & Preferences

    public func setAppearance(_ mode: AppAppearance) {
        appearance = mode
        defaults.set(mode.rawValue, forKey: Keys.appearance)
    }

    public func selectPresetAccent(_ accent: PresetAccent) {
        presetAccent = accent
        customAccentHex = nil
        defaults.set(accent.rawValue, forKey: Keys.presetAccent)
        defaults.removeObject(forKey: Keys.customAccentHex)
    }

    public func selectCustomAccent(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let formatted = cleaned.hasPrefix("#") ? cleaned.uppercased() : "#\(cleaned.uppercased())"
        customAccentHex = formatted
        defaults.set(formatted, forKey: Keys.customAccentHex)
    }

    /// Reconciles `launchAtLogin` against macOS Login Items (`0` writes to `SMAppService`; never mutates `autoHideWhenDisconnected`).
    public func syncLaunchAtLoginFromSystem() {
        (credentials as? ClassicKeychainStore)?.invalidateExistenceCache()
        switch loginItems.status() {
        case .enabled:
            if needsLoginItemApproval {
                needsLoginItemApproval = false
            }
            if !launchAtLogin {
                launchAtLogin = true
            }
        case .notRegistered:
            if needsLoginItemApproval {
                needsLoginItemApproval = false
            }
            if launchAtLogin {
                launchAtLogin = false
            }
        case .requiresApproval:
            if launchAtLogin {
                launchAtLogin = false
            }
        case .notFound:
            break
        }
    }

    @discardableResult
    public func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        if enabled {
            if loginItems.isTranslocatedOrReadOnlyVolume {
                launchAtLogin = false
                launchAtLoginSyncRevision &+= 1
                showToast("请先将 MiFiBar 移入「应用程序」文件夹后再开启开机自启")
                return false
            }

            var regError: NSError?
            if loginItems.status() != .enabled {
                do {
                    try loginItems.register()
                } catch {
                    let nsErr = error as NSError
                    // `kSMErrorAlreadyRegistered == 12` can occur after overwriting an ad-hoc signed `.app` bundle;
                    // unregister stale BTM entry once and re-register cleanly.
                    if nsErr.code == 12 && loginItems.status() != .enabled {
                        try? loginItems.unregister()
                        do {
                            try loginItems.register()
                            regError = nil
                        } catch {
                            regError = error as NSError
                        }
                    } else {
                        regError = nsErr
                    }
                }
            }

            let postStatus = loginItems.status()
            if postStatus == .enabled || (postStatus == .notFound && regError == nil) {
                needsLoginItemApproval = false
                launchAtLogin = true
                return true
            } else {
                launchAtLogin = false
                launchAtLoginSyncRevision &+= 1
                if postStatus == .requiresApproval || regError?.code == 11 {
                    needsLoginItemApproval = true
                } else {
                    needsLoginItemApproval = false
                    let detail = regError?.localizedDescription ?? "系统未允许注册登录项"
                    showToast("无法开启登录时自动启动：\(detail)")
                }
                return false
            }
        } else {
            try? loginItems.unregister()
            if loginItems.status() != .enabled {
                launchAtLogin = false
                needsLoginItemApproval = false
                return true
            } else {
                launchAtLogin = true
                launchAtLoginSyncRevision &+= 1
                showToast("无法取消开机登录项，请在系统设置中移除")
                return false
            }
        }
    }

    public func dismissLoginItemApprovalBanner() {
        needsLoginItemApproval = false
        if loginItems.status() == .requiresApproval {
            try? loginItems.unregister()
        }
    }

    public func setAutoHide(_ enabled: Bool) {
        if enabled {
            autoHideWhenDisconnected = true
            defaults.set(true, forKey: Keys.autoHide)
            isOnTargetNetwork = routeMonitor.checkReachable(gatewayIP: gatewayIP)
            if !isOnTargetNetwork {
                showToast("当前未连接设备，关闭面板后图标将自动隐藏")
            }
        } else {
            cancelGracePeriod()
            autoHideWhenDisconnected = false
            defaults.set(false, forKey: Keys.autoHide)
        }
    }

    public func openLoginItemsSystemSettings() {
        loginItems.openSystemSettingsLoginItems()
    }

    public func setAllowUnverifiedZteWrites(_ enabled: Bool) {
        allowUnverifiedZteWrites = enabled
        defaults.set(enabled, forKey: Keys.allowUnverifiedWrites)
    }

    public func setGatewayBackend(mode: GatewayBackendMode, openWrtHost: String, openWrtUsername: String) {
        gatewayBackendMode = mode
        self.openWrtHost = openWrtHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = openWrtUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        self.openWrtUsername = user.isEmpty ? "root" : user
        defaults.set(mode.rawValue, forKey: Keys.gatewayBackendMode)
        defaults.set(self.openWrtHost, forKey: Keys.openWrtHost)
        defaults.set(self.openWrtUsername, forKey: Keys.openWrtUsername)
        let client = routerClient
        let host = self.openWrtHost
        let username = self.openWrtUsername
        Task {
            await client.configureBackend(
                mode: mode,
                openWrtHost: host.isEmpty ? nil : host,
                openWrtUsername: username
            )
            await client.resetSession()
        }
    }

    public func copyDiagnosticSnapshot() async {
        guard !isExportingDiagnostic else { return }
        isExportingDiagnostic = true
        defer { isExportingDiagnostic = false }
        let ip = gatewayIP
        let client = routerClient
        do {
            let json = try await client.fetchRedactedDiagnosticJSON(ip: ip)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(json, forType: .string)
            showToast("已复制脱敏适配快照到剪贴板")
        } catch {
            let errMsg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            showToast("复制快照失败：\(errMsg)")
        }
    }

    // MARK: - Quota & Ledger (1 GB = 1024^3 bytes)

    public var preferredQuotaSim: SimCardOption {
        let cards = supportedCards
        let scheme = currentSimSlotScheme
        if let active = snapshot?.activeSim, cards.contains(active) {
            return active
        }
        if let recorded = ledgerStore.recordedLastActiveSim, cards.contains(recorded) {
            return recorded
        }
        if let withRecord = cards.first(where: { ledgerStore.hasRecord(for: $0, scheme: scheme) }) {
            return withRecord
        }
        return cards.contains(.sim2) ? .sim2 : (cards.first ?? .sim2)
    }

    private func validOnlineRawBytes(for card: SimCardOption) -> UInt64? {
        guard isOnline,
              let snap = snapshot,
              snap.activeSim == card,
              snap.hasValidDeviceRawBytes != false else {
            return nil
        }
        return snap.deviceRawUsedBytes
    }

    public func trafficSummary(for card: SimCardOption?) -> SimTrafficSummary {
        let target = card ?? preferredQuotaSim
        let liveRaw = validOnlineRawBytes(for: target)
        return ledgerStore.summary(
            for: target,
            scheme: currentSimSlotScheme,
            liveDeviceRawBytes: liveRaw,
            now: nowProvider()
        )
    }

    public var totalTodayTrafficUsedGB: Double {
        ledgerStore.totalTodayUsedGB(
            supportedCards: supportedCards,
            scheme: currentSimSlotScheme,
            now: nowProvider()
        )
    }

    public var totalTrafficUsedGB: Double {
        ledgerStore.totalCurrentMonthUsedGB(
            supportedCards: supportedCards,
            scheme: currentSimSlotScheme,
            now: nowProvider()
        )
    }

    public func saveLocalQuota(for card: SimCardOption, quotaGB: Double, resetDay: Int) {
        let clampedDay = min(28, max(1, resetDay))
        let clampedQuota = quotaGB.isFinite ? min(TrafficLedgerStore.maxSupportedGB, max(0, quotaGB)) : 0
        let cleanQuota = (clampedQuota * 10).rounded() / 10
        let scheme = currentSimSlotScheme
        let title = card.shortTitle(for: scheme)
        ledgerStore.saveQuota(for: card, scheme: scheme, quotaGB: cleanQuota, resetDay: clampedDay, now: nowProvider())
        objectWillChange.send()
        if cleanQuota > 0 {
            let qText = abs(cleanQuota.rounded() - cleanQuota) < 0.001
                ? String(format: "%.0f", cleanQuota)
                : String(format: "%.1f", cleanQuota)
            showToast("已保存 \(title) 套餐：\(qText) GB，每月 \(clampedDay) 日清零")
        } else {
            showToast("已将 \(title) 设为不限套餐（每月 \(clampedDay) 日清零）")
        }
    }

    public func calibrateLocalUsage(for card: SimCardOption, usedGB: Double) {
        let cleanUsed = usedGB.isFinite ? min(TrafficLedgerStore.maxSupportedGB, max(0, usedGB)) : 0
        let isActive = isOnline && (snapshot?.activeSim == card)
        let scheme = currentSimSlotScheme
        let title = card.shortTitle(for: scheme)
        ledgerStore.calibrateUsage(
            for: card,
            scheme: scheme,
            usedGB: cleanUsed,
            currentOnlineRawBytes: validOnlineRawBytes(for: card),
            isCurrentlyActiveCard: isActive,
            now: nowProvider()
        )
        let updatedSummary = ledgerStore.summary(for: card, scheme: scheme, liveDeviceRawBytes: nil, now: nowProvider())
        objectWillChange.send()
        showToast(String(format: "已将 %@ %@校准为 %.2f GB", title, updatedSummary.cycleUsedLabel, cleanUsed))
    }

    public var currentNow: Date {
        nowProvider()
    }

    public func openSettingsForCalibration(card: SimCardOption? = nil) {
        let candidate = card ?? snapshot?.activeSim ?? preferredQuotaSim
        let validCards = supportedCards
        pendingCalibrationCard = validCards.contains(candidate) ? candidate : preferredQuotaSim
        isSettingsOpen = true
    }

    public func consumePendingCalibrationCard() -> SimCardOption? {
        defer { pendingCalibrationCard = nil }
        return pendingCalibrationCard
    }

    public func dismissTrafficGapWarning(for card: SimCardOption? = nil) {
        let target = card ?? snapshot?.activeSim ?? preferredQuotaSim
        let scheme = currentSimSlotScheme
        let title = target.shortTitle(for: scheme)
        ledgerStore.dismissGapWarning(for: target, scheme: scheme, now: nowProvider())
        objectWillChange.send()
        showToast("已忽略 \(title) 本账期漏记提示")
    }

    public func resetLocalUsage(for card: SimCardOption) {
        let isActive = isOnline && (snapshot?.activeSim == card)
        let scheme = currentSimSlotScheme
        let title = card.shortTitle(for: scheme)
        ledgerStore.resetUsage(
            for: card,
            scheme: scheme,
            currentOnlineRawBytes: validOnlineRawBytes(for: card),
            isCurrentlyActiveCard: isActive,
            now: nowProvider()
        )
        objectWillChange.send()
        showToast("已归零 \(title) 本地流量统计")
    }

    // MARK: - Connection & OTA Guard

    public func hasSavedPassword(for ip: String) -> Bool {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GatewayIPValidator.isValidRFC1918(trimmed) else { return false }
        return credentials.hasPassword(for: trimmed)
    }

    public func saveAndTestConnection(gatewayIP newIPRaw: String, password: String?) async -> Bool {
        guard !isWriteLocked else {
            connectionFeedbackIsError = true
            connectionFeedbackText = "正在执行操作，请稍候再试"
            return false
        }
        let trimmedIP = newIPRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GatewayIPValidator.isValidRFC1918(trimmedIP) else {
            let msg = RouterClientError.invalidGatewayIP.localizedDescription
            connectionFeedbackIsError = true
            connectionFeedbackText = msg
            return false
        }

        isWriteBusy = true
        cancelActiveBackgroundSampleRequests()
        extendGracePeriod(seconds: 30.0)
        defer {
            isWriteBusy = false
            extendGracePeriod(seconds: 15.0)
        }
        let credEpochAtStart = credentialMutationEpoch

        let ipChanged = (trimmedIP != self.gatewayIP)
        // Preserve leading/trailing spaces in passwords; only strip stray newline characters.
        let cleanedPwd = password?.trimmingCharacters(in: .newlines)
        let hasNewPwd = (cleanedPwd?.isEmpty == false)
        let client = routerClient

        if ipChanged {
            sessionEpoch &+= 1
            inFlightPollTask?.cancel()
            inFlightPollTask = nil
            inFlightPollIncludesDetails = false
            inFlightPollIsPostWrite = false
            activeTabDetailTask?.cancel()
            activeTabDetailTask = nil
            resetGatewayRuntimeState()
            await client.resetSession()
            self.gatewayIP = trimmedIP
            self.isOnTargetNetwork = routeMonitor.checkReachable(gatewayIP: trimmedIP)
            if autoHideWhenDisconnected && !self.isOnTargetNetwork {
                extendGracePeriod(seconds: 10.0)
            }
            defaults.set(true, forKey: Keys.gatewayManuallyPinned)
        }
        defaults.set(trimmedIP, forKey: Keys.gatewayIP)

        do {
            // Verify target is a supported ZTE MiFi BEFORE saving or sending password (inside unstructured Task to survive popover close)
            let explicitPwd: String? = hasNewPwd ? cleanedPwd : nil
            let allowExp = allowUnverifiedZteWrites
            let verifyTask = Task {
                try await client.verifyGatewayAndOptionalAuth(
                    ip: trimmedIP,
                    explicitPassword: explicitPwd,
                    allowUnverifiedWrites: allowExp
                )
            }
            let parsed = try await verifyTask.value
            if hasNewPwd, let pwd = cleanedPwd {
                guard credEpochAtStart == credentialMutationEpoch else {
                    connectionFeedbackIsError = true
                    connectionFeedbackText = "密码保存已取消"
                    return false
                }
                try credentials.savePassword(pwd, for: trimmedIP)
                await client.clearRejectedLatch(for: trimmedIP)
            }
            syncLedgerDeviceScope(for: parsed.snapshot, ip: trimmedIP)
            snapshot = parsed.snapshot
            persistSnapshotMetadataAndCache(parsed.snapshot, ip: trimmedIP, persistSnapshot: false)
            if !supportsSimSwitching && selectedTab == .sim {
                selectedTab = .overview
            }
            if !isOnline { isOnline = true }
            if isConnecting { isConnecting = false }
            await refreshAfterWrite(includeTabDetails: isPopoverOpen)

            let labelModel = !parsed.snapshot.deviceDisplayName.isEmpty
                ? parsed.snapshot.deviceDisplayName
                : parsed.snapshot.modelName
            let successMsg = hasNewPwd ? "密码验证通过并已保存" : "网关连接验证通过 (\(labelModel))"
            connectionFeedbackIsError = false
            connectionFeedbackText = successMsg
            return true
        } catch {
            if !isPopoverOpen, trimmedIP == self.gatewayIP {
                switch error {
                case RouterClientError.notF50Pro,
                     RouterClientError.redirectBlocked,
                     RouterClientError.httpStatus,
                     RouterClientError.invalidGatewayIP:
                    isForeignGatewayInCurrentEpoch = true
                    hasPollFailedInCurrentEpoch = true
                    disarmBackgroundSampling(cancelInFlight: false)
                default:
                    break
                }
            }
            // Keep Settings connection test errors inside Settings; never pollute main dashboard toast.
            let errMsg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            connectionFeedbackIsError = true
            connectionFeedbackText = errMsg
            return false
        }
    }

    public func clearSavedPassword(for targetIP: String? = nil) {
        guard !isWriteLocked else {
            showToast("正在执行操作，请稍候")
            return
        }
        let ip = (targetIP ?? gatewayIP).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return }
        credentialMutationEpoch &+= 1
        let mutationEpoch = credentialMutationEpoch
        let ipSnapshot = gatewayIP
        credentials.deletePassword(for: ip)
        connectionFeedbackText = nil
        connectionFeedbackIsError = false
        let isCurrent = (ip == gatewayIP)
        let needsReadAuth = isCurrent && (
            snapshot?.requiresAuthForRead == true
            || snapshot.map(Self.isMU3353Snapshot) == true
        )
        let client = routerClient
        Task { @MainActor [weak self] in
            await client.clearRejectedLatch(for: ip)
            if isCurrent {
                await client.resetSession()
                guard let self,
                      self.credentialMutationEpoch == mutationEpoch,
                      self.gatewayIP == ipSnapshot,
                      !self.isWriteLocked else { return }
                if needsReadAuth {
                    await self.refreshAfterWrite(includeTabDetails: false)
                }
            }
        }
        objectWillChange.send()
        showToast("已清除 \(ip) 保存的管理密码")
    }

    // MARK: - Router Write Actions (Bounded Unstructured Tasks Survive Popover Close)

    private func runProtectedWrite(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        guard !isWriteLocked else {
            throw RouterClientError.writeRejected("正在执行上一项操作，请稍候")
        }

        isWriteBusy = true
        cancelActiveBackgroundSampleRequests()
        extendGracePeriod(seconds: 45.0)
        defer {
            isWriteBusy = false
            extendGracePeriod(seconds: 15.0)
        }

        // Run inside an unstructured Task so closing the popover never aborts an in-flight POST/poll
        let task = Task {
            try await operation()
        }
        try await task.value
    }

    private func handleWriteError(_ error: Error) {
        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        switch error {
        case RouterClientError.missingPassword:
            showToast("请先填写后台管理密码", openSettingsAction: !isSettingsOpen)
        case RouterClientError.badPassword, RouterClientError.badPasswordRepeated:
            showToast("密码已修改，请在设置中更新", openSettingsAction: !isSettingsOpen)
        case RouterClientError.unverifiedModelWriteBlocked:
            showToast(msg, openSettingsAction: !isSettingsOpen, durationSeconds: Self.actionToastDuration)
        case RouterClientError.duplicateUser:
            showToast("网页后台正在登录使用中，请退出网页后再操作", durationSeconds: Self.actionToastDuration)
        case RouterClientError.simSlotEmpty, RouterClientError.simPinRequired:
            showToast(msg, durationSeconds: Self.actionToastDuration)
        default:
            showToast(msg)
        }
    }

    public func renameDevice(_ device: ConnectedDevice, to newName: String) async -> Bool {
        let validName: String
        switch DeviceNameValidator.validate(newName) {
        case .success(let v):
            validName = v
        case .failure(let err):
            showToast(err.localizedDescription)
            return false
        }

        let ip = gatewayIP
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient
        do {
            try await runProtectedWrite {
                try await client.renameDevice(
                    ip: ip,
                    wireMac: device.wireMac,
                    rawWireMac: device.rawWireMac,
                    newName: validName,
                    allowUnverifiedWrites: allowExp
                )
            }
            if let idx = onlineDevices.firstIndex(where: { $0.id == device.id }) {
                onlineDevices[idx].name = validName
            }
            lastDerivedDevicesInputs = nil
            await refreshActiveTabDetails()
            showToast("已重命名为「\(validName)」")
            return true
        } catch {
            handleWriteError(error)
            return false
        }
    }

    public func blockDevice(_ device: ConnectedDevice) async -> Bool {
        if device.isSelf {
            showToast(RouterClientError.selfBlockForbidden.localizedDescription)
            return false
        }
        let ip = gatewayIP
        let userIp = lastUserIpAddr
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient

        do {
            try await runProtectedWrite {
                // Always read real-time `getifaddrs` right before ACL write so this Mac can never be blacklisted
                let liveLocalId = LocalNetworkInspector.activeIdentity()
                try await client.blockDevice(
                    ip: ip,
                    device: device,
                    userIpAddr: userIp,
                    localIdentity: liveLocalId,
                    allowUnverifiedWrites: allowExp
                )
            }
            lastDerivedDevicesInputs = nil
            await refreshAfterWrite(includeTabDetails: isPopoverOpen)
            showToast("已将「\(device.name)」加入黑名单")
            return true
        } catch {
            handleWriteError(error)
            return false
        }
    }

    public func unblockDevice(_ device: BlockedDevice) async -> Bool {
        let ip = gatewayIP
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient
        do {
            try await runProtectedWrite {
                try await client.unblockDevice(
                    ip: ip,
                    wireMac: device.wireMac,
                    allowUnverifiedWrites: allowExp
                )
            }
            lastDerivedDevicesInputs = nil
            await refreshAfterWrite(includeTabDetails: isPopoverOpen)
            showToast("已将「\(device.name)」移出黑名单")
            return true
        } catch {
            handleWriteError(error)
            return false
        }
    }

    public func markSmsRead(_ item: SmsItem) async {
        guard item.tag == .unread, !isWriteLocked else { return }
        let ip = gatewayIP
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient
        do {
            try await runProtectedWrite {
                try await client.markSmsRead(ip: ip, id: item.id, allowUnverifiedWrites: allowExp)
            }
            if let idx = smsItems.firstIndex(where: { $0.id == item.id }) {
                smsItems[idx].tag = .read
            }
            if let snap = snapshot, snap.unreadSmsCount > 0 {
                snapshot?.unreadSmsCount = max(0, snap.unreadSmsCount - 1)
            }
            showToast("已标记为已读")
        } catch {
            handleWriteError(error)
        }
    }

    public func copyOtp(_ item: SmsItem, code: String) async {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(code, forType: .string)

        // Only fire `SET_MSG_READ` when SMS is unread (`tag == 1`), write is unlocked, and password is saved
        guard item.tag == .unread, !isWriteLocked, hasSavedPassword(for: gatewayIP) else {
            showToast("已复制验证码 \(code)")
            return
        }

        let ip = gatewayIP
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient
        do {
            try await runProtectedWrite {
                try await client.markSmsRead(ip: ip, id: item.id, allowUnverifiedWrites: allowExp)
            }
            if let idx = smsItems.firstIndex(where: { $0.id == item.id }) {
                smsItems[idx].tag = .read
            }
            if let snap = snapshot, snap.unreadSmsCount > 0 {
                snapshot?.unreadSmsCount = max(0, snap.unreadSmsCount - 1)
            }
            showToast("已复制验证码 \(code) 并同步标已读")
        } catch {
            showToast("已复制验证码 \(code)")
        }
    }

    public var unreadSmsItems: [SmsItem] {
        smsItems.filter { $0.tag == .unread }
    }

    public var nonUnreadSmsItems: [SmsItem] {
        smsItems.filter { $0.tag.isBatchDeletable }
    }

    public func markAllSmsRead() async -> Bool {
        let unread = unreadSmsItems.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !unread.isEmpty else { return true }
        let ids = unread.map(\.id)
        let idSet = Set(ids)
        let ip = gatewayIP
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient

        do {
            try await runProtectedWrite {
                try await client.markSmsReadBatch(ip: ip, ids: ids, allowUnverifiedWrites: allowExp)
            }
            for idx in smsItems.indices where idSet.contains(smsItems[idx].id) {
                smsItems[idx].tag = .read
            }
            snapshot?.unreadSmsCount = 0
            await refreshActiveTabDetails()
            showToast("已将 \(idSet.count) 条短信标为已读")
            return true
        } catch {
            handleWriteError(error)
            return false
        }
    }

    /// Returns up to `limit` oldest non-unread SMS items (since `smsItems` is sorted newest-first, takes suffix).
    public func oldestNonUnreadSmsItems(limit: Int = 20) -> [SmsItem] {
        let candidates = nonUnreadSmsItems
        guard limit > 0 else { return [] }
        return Array(candidates.suffix(limit))
    }

    public func deleteSms(_ item: SmsItem) async -> Bool {
        let ip = gatewayIP
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient
        do {
            try await runProtectedWrite {
                try await client.deleteSms(ip: ip, id: item.id, allowUnverifiedWrites: allowExp)
            }
            smsItems.removeAll { $0.id == item.id }
            smsUsedCount = max(0, smsUsedCount - 1)
            if item.tag == .unread, let snap = snapshot, snap.unreadSmsCount > 0 {
                snapshot?.unreadSmsCount = max(0, snap.unreadSmsCount - 1)
            }
            lastSyncedSmsEpoch = nil
            await refreshActiveTabDetails()
            showToast("已删除短信")
            return true
        } catch {
            handleWriteError(error)
            return false
        }
    }

    public func deleteSmsBatch(_ items: [SmsItem]) async -> Bool {
        let validItems = items.filter {
            $0.tag.isBatchDeletable && !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !validItems.isEmpty else { return true }
        let ids = validItems.map(\.id)
        let idSet = Set(ids)
        let ip = gatewayIP
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient

        do {
            try await runProtectedWrite {
                try await client.deleteSmsBatch(ip: ip, ids: ids, allowUnverifiedWrites: allowExp)
            }
            smsItems.removeAll { idSet.contains($0.id) }
            smsUsedCount = max(0, smsUsedCount - idSet.count)
            lastSyncedSmsEpoch = nil
            await refreshActiveTabDetails()
            showToast("已清理 \(idSet.count) 条短信")
            return true
        } catch {
            handleWriteError(error)
            return false
        }
    }

    public func sendSms(to recipient: String, body: String) async -> Bool {
        let activeSim = snapshot?.activeSim
        let scheme = currentSimSlotScheme
        let allowExp = allowUnverifiedZteWrites
        let used = smsUsedCount
        let total = smsTotalCapacity
        let ip = gatewayIP
        let client = routerClient
        let submittedRecipientDraft = smsDraftRecipient
        let submittedBodyDraft = smsDraftBody

        do {
            try await runProtectedWrite {
                try await client.sendSms(
                    ip: ip,
                    recipient: recipient,
                    body: body,
                    activeSim: activeSim,
                    scheme: scheme,
                    smsUsed: used,
                    smsTotal: total,
                    allowUnverifiedWrites: allowExp
                )
            }
            // Clear draft ONLY after confirmed send (`sms_cmd_status_result == "3"`), preserving any new text typed meanwhile
            if smsDraftRecipient == submittedRecipientDraft {
                smsDraftRecipient = ""
            }
            if smsDraftBody == submittedBodyDraft {
                smsDraftBody = ""
            }
            await refreshAfterWrite(includeTabDetails: isPopoverOpen)
            showToast("短信已发送至 \(recipient.trimmingCharacters(in: .whitespacesAndNewlines))")
            return true
        } catch {
            // Refresh SMS list even on failure because firmware writes `tag=3` failed record into NV
            await refreshActiveTabDetails()
            handleWriteError(error)
            return false
        }
    }

    public func switchSim(to target: SimCardOption) async -> Bool {
        if snapshot?.activeSim == target {
            return true
        }
        guard !isWriteLocked else {
            showToast("正在执行操作，请稍候")
            return false
        }

        isWriteBusy = true
        cancelActiveBackgroundSampleRequests()
        switchingTargetSim = target
        lastActiveCellRadio = nil
        extendGracePeriod(seconds: 60.0)

        let ip = gatewayIP
        let scheme = currentSimSlotScheme
        let allowExp = allowUnverifiedZteWrites
        let client = routerClient

        defer {
            switchingTargetSim = nil
            isWriteBusy = false
            extendGracePeriod(seconds: 15.0)
        }

        do {
            let task = Task {
                try await client.switchSim(
                    ip: ip,
                    target: target,
                    scheme: scheme,
                    allowUnverifiedWrites: allowExp
                )
            }
            try await task.value
            switchingTargetSim = nil
            await refreshAfterWrite(includeTabDetails: isPopoverOpen)
            showToast("已切换至 \(target.shortTitle(for: currentSimSlotScheme))")
            return true
        } catch {
            switchingTargetSim = nil
            await refreshAfterWrite(includeTabDetails: isPopoverOpen)
            handleWriteError(error)
            return false
        }
    }

    // MARK: - In-App Self-Updater & Project Links

    public static let cnbRepositoryURL = URL(string: "https://cnb.cool/xxooioo/MiFiBar")!
    public static let githubRepositoryURL = URL(string: "https://github.com/xxooioo/MiFiBar")!
    public static let defaultReleasesURL = URL(string: "https://cnb.cool/xxooioo/MiFiBar/-/releases/latest")!
    public static let feedbackEmail = "adsyousb@163.com"

    public func copyFeedbackEmail() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(Self.feedbackEmail, forType: .string)
        showToast("已复制反馈邮箱")
    }

    public var currentAppVersion: String {
        appUpdater.currentVersion
    }

    public var canPerformInPlaceUpdate: Bool {
        appUpdater.canUpdateInPlace
    }

    /// True when a new release has been discovered or is actively downloading/verifying/installing,
    /// lighting the header gear badge dot while keeping `appUpdateCard` in its fixed Settings slot.
    public var hasAvailableUpdateBadge: Bool {
        switch updateState {
        case .available, .downloading, .verifying, .installing, .failed(_, .some):
            return true
        case .idle, .checking, .upToDate, .failed(_, .none):
            return false
        }
    }

    public func setAutoCheckUpdates(_ enabled: Bool) {
        autoCheckUpdates = enabled
        defaults.set(enabled, forKey: Keys.autoCheckUpdates)
        if enabled {
            startPeriodicAutoUpdateScheduleIfNeeded()
            triggerAutoUpdateCheckIfDue()
        } else {
            periodicUpdateLoopTask?.cancel()
            periodicUpdateLoopTask = nil
            autoUpdateCheckTask?.cancel()
            autoUpdateCheckTask = nil
        }
    }

    public func setIncludePrereleaseUpdates(_ enabled: Bool) {
        let wasEnabled = includePrereleaseUpdates
        includePrereleaseUpdates = enabled
        defaults.set(enabled, forKey: Keys.includePrereleaseUpdates)

        if wasEnabled && !enabled {
            autoUpdateCheckTask?.cancel()
            autoUpdateCheckTask = nil
            switch updateState {
            case .available(let release) where release.isPrerelease:
                updateActionGeneration &+= 1
                updateState = .idle
            case .failed(_, let .some(release)) where release.isPrerelease:
                updateActionGeneration &+= 1
                updateState = .idle
            case .upToDate:
                updateActionGeneration &+= 1
                updateState = .idle
            default:
                break
            }
        } else if !wasEnabled && enabled {
            if case .upToDate = updateState {
                updateActionGeneration &+= 1
                updateState = .idle
            }
        }
    }

    public func startPeriodicAutoUpdateScheduleIfNeeded() {
        periodicUpdateLoopTask?.cancel()
        periodicUpdateLoopTask = nil
        guard autoCheckUpdates else { return }

        periodicUpdateLoopTask = Task { @MainActor [weak self] in
            let sleepNs = UInt64(Self.autoUpdateCheckInterval * 1_000_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: sleepNs)
                guard !Task.isCancelled, let self, self.autoCheckUpdates else { return }
                self.triggerAutoUpdateCheckIfDue()
            }
        }
    }

    var isAutoUpdateCheckInFlight: Bool {
        autoUpdateCheckTask != nil
    }

    /// Performs a silent background update check on app launch (once per app process) and whenever >= 24h have elapsed
    /// since the last successful check while `autoCheckUpdates` is ON. Network errors are ignored silently without alerting the user.
    public func triggerAutoUpdateCheckIfDue() {
        guard autoCheckUpdates, autoUpdateCheckTask == nil else { return }

        switch updateState {
        case .checking, .downloading, .verifying, .installing:
            return
        case .idle, .upToDate, .available, .failed:
            break
        }

        let now = nowProvider()
        let lastChecked = defaults.double(forKey: Keys.lastUpdateCheckTimestamp)
        if hasCompletedLaunchUpdateCheck,
           lastChecked > 0,
           (now.timeIntervalSince1970 - lastChecked) < Self.autoUpdateCheckInterval {
            return
        }
        if let lastFail = lastSilentUpdateFailureAt, now.timeIntervalSince(lastFail) < 60 {
            return
        }

        let updater = appUpdater
        let includePrerelease = includePrereleaseUpdates
        autoUpdateCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.autoUpdateCheckTask = nil }
            do {
                let candidate = try await updater.checkForUpdates(includePrerelease: includePrerelease)
                guard !Task.isCancelled else { return }
                self.hasCompletedLaunchUpdateCheck = true
                self.lastSilentUpdateFailureAt = nil
                self.defaults.set(self.nowProvider().timeIntervalSince1970, forKey: Keys.lastUpdateCheckTimestamp)

                switch self.updateState {
                case .checking, .downloading, .verifying, .installing:
                    return
                case .idle, .upToDate, .failed(_, .none):
                    if let release = candidate, (self.includePrereleaseUpdates || !release.isPrerelease) {
                        self.updateState = .available(release)
                    }
                case .available(let existing):
                    if let release = candidate, (self.includePrereleaseUpdates || !release.isPrerelease) {
                        if AppUpdater.shouldAdoptRefreshedRelease(release, over: existing) {
                            self.updateState = .available(release)
                        }
                    } else if candidate == nil, AppUpdater.hasMutableDownloadURL(existing) {
                        self.updateState = .idle
                    }
                case .failed(_, let .some(existing)):
                    if let release = candidate, (self.includePrereleaseUpdates || !release.isPrerelease) {
                        if AppUpdater.shouldAdoptRefreshedRelease(release, over: existing),
                           release != existing {
                            self.updateState = .available(release)
                        }
                    } else if candidate == nil, AppUpdater.hasMutableDownloadURL(existing) {
                        self.updateState = .idle
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.lastSilentUpdateFailureAt = self.nowProvider()
            }
        }
    }

    public func checkForUpdates() async {
        switch updateState {
        case .checking, .downloading, .verifying, .installing:
            return
        case .idle, .upToDate, .available, .failed:
            break
        }

        autoUpdateCheckTask?.cancel()
        autoUpdateCheckTask = nil
        updateActionTask?.cancel()
        updateActionGeneration &+= 1
        let generation = updateActionGeneration
        updateState = .checking
        let updater = appUpdater
        let includePrerelease = includePrereleaseUpdates

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let release = try await updater.checkForUpdates(includePrerelease: includePrerelease),
                   (self.includePrereleaseUpdates || !release.isPrerelease) {
                    guard !Task.isCancelled, self.updateActionGeneration == generation else { return }
                    self.hasCompletedLaunchUpdateCheck = true
                    self.lastSilentUpdateFailureAt = nil
                    self.defaults.set(self.nowProvider().timeIntervalSince1970, forKey: Keys.lastUpdateCheckTimestamp)
                    self.updateState = .available(release)
                } else {
                    guard !Task.isCancelled, self.updateActionGeneration == generation else { return }
                    self.hasCompletedLaunchUpdateCheck = true
                    self.lastSilentUpdateFailureAt = nil
                    self.defaults.set(self.nowProvider().timeIntervalSince1970, forKey: Keys.lastUpdateCheckTimestamp)
                    self.updateState = .upToDate(checkedVersion: updater.currentVersion)
                }
            } catch is CancellationError {
                if self.updateActionGeneration == generation, case .checking = self.updateState {
                    self.updateState = .idle
                }
            } catch {
                guard !Task.isCancelled, self.updateActionGeneration == generation else { return }
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self.updateState = .failed(message: msg, fallbackRelease: nil)
            }
        }
        updateActionTask = task
        await task.value
    }

    public func installAvailableUpdate() async {
        let initialRelease: AvailableRelease
        switch updateState {
        case .available(let rel):
            initialRelease = rel
        case .failed(_, let .some(rel)):
            initialRelease = rel
        default:
            return
        }

        guard !isWriteLocked else {
            showToast(AppUpdateError.writeOperationInProgress.localizedDescription)
            return
        }

        guard appUpdater.canUpdateInPlace else {
            updateState = .failed(
                message: AppUpdateError.bundleNotWritable.localizedDescription,
                fallbackRelease: initialRelease
            )
            return
        }

        autoUpdateCheckTask?.cancel()
        autoUpdateCheckTask = nil
        updateActionTask?.cancel()
        updateActionGeneration &+= 1
        let generation = updateActionGeneration
        updateState = .downloading(initialRelease, progress: 0.0)
        let updater = appUpdater
        let includePrerelease = includePrereleaseUpdates

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var activeRelease = initialRelease
            do {
                // Re-fetch latest manifest before downloading so stale cached releases
                // (especially CNB's mutable unversioned package URLs) seamlessly upgrade.
                do {
                    let refreshed = try await updater.checkForUpdates(includePrerelease: includePrerelease)
                    guard !Task.isCancelled, self.updateActionGeneration == generation else { return }
                    self.hasCompletedLaunchUpdateCheck = true
                    self.lastSilentUpdateFailureAt = nil
                    self.defaults.set(self.nowProvider().timeIntervalSince1970, forKey: Keys.lastUpdateCheckTimestamp)

                    if let fresh = refreshed,
                       (self.includePrereleaseUpdates || !fresh.isPrerelease),
                       AppUpdater.shouldAdoptRefreshedRelease(fresh, over: activeRelease) {
                        activeRelease = fresh
                        self.updateState = .downloading(activeRelease, progress: 0.0)
                    } else if refreshed == nil, AppUpdater.hasMutableDownloadURL(activeRelease) {
                        self.updateState = .upToDate(checkedVersion: updater.currentVersion)
                        return
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Metadata endpoint transiently failed; still attempt installing `activeRelease`
                    // (integrity remains enforced by mandatory SHA-256 + bundle verification).
                }

                guard !Task.isCancelled, self.updateActionGeneration == generation else { return }
                try await updater.downloadVerifyAndInstall(
                    release: activeRelease,
                    includePrerelease: self.includePrereleaseUpdates,
                    canProceedBeforeTerminate: { [weak self] in
                        guard let self, self.updateActionGeneration == generation else { return false }
                        return !self.isWriteLocked
                    },
                    onStageChange: { [weak self] stage in
                        guard let self,
                              !Task.isCancelled,
                              self.updateActionGeneration == generation else { return }
                        switch stage {
                        case .downloading(let rel, _), .verifying(let rel), .installing(let rel):
                            activeRelease = rel
                        default:
                            break
                        }
                        self.updateState = stage
                    }
                )
            } catch is CancellationError {
                if self.updateActionGeneration == generation {
                    self.updateState = .available(activeRelease)
                }
            } catch {
                guard !Task.isCancelled, self.updateActionGeneration == generation else { return }
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self.updateState = .failed(message: msg, fallbackRelease: activeRelease)
            }
        }
        updateActionTask = task
        await task.value
    }

    public func cancelUpdateDownload() {
        updateActionGeneration &+= 1
        updateActionTask?.cancel()
        updateActionTask = nil
        switch updateState {
        case .downloading(let rel, _), .verifying(let rel):
            updateState = .available(rel)
        case .checking:
            updateState = .idle
        default:
            break
        }
    }

    public func openUpdateReleasePage(_ url: URL? = nil) {
        let target: URL = {
            if let url { return url }
            switch updateState {
            case .available(let rel),
                 .downloading(let rel, _),
                 .verifying(let rel),
                 .installing(let rel):
                return rel.htmlURL
            case .failed(_, let .some(rel)):
                return rel.htmlURL
            default:
                return Self.defaultReleasesURL
            }
        }()
        NSWorkspace.shared.open(target)
    }

    public func openExternalURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
