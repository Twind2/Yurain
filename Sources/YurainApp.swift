import SwiftUI
import AppKit
import ServiceManagement
@preconcurrency import UserNotifications

struct PortSnapshot: Identifiable {
    let id: String
    let kind: String
    let number: Int
    let connected: Bool
    let role: String
    let deviceName: String
    let devicePersistentIdentity: String
    let hasUSBData: Bool
    let hasThunderbolt: Bool
    let hasDisplayPort: Bool
    let isPowerSink: Bool
    let isPowerSource: Bool
    let protocols: String
    let speedText: String
    let orientation: String
    let actualVoltage: Double
    let actualCurrent: Double
    let actualPower: Double
    let configuredVoltage: Double
    let configuredCurrent: Double
    let ratedPower: Double
    let overcurrent: Int
    let cableSummary: String
    let cableDetails: String
    let deviceLive: Bool
    let guarded: Bool
    let lidGuarded: Bool
}

enum LidContinuationState: Equatable {
    case checking
    case off
    case enabling
    case on
    case external
    case awaitingApproval
    case paused(String)
    case failed(String)

    var active: Bool { self == .on || self == .external }
    var text: String {
        switch self {
        case .checking: return "正在检查…"
        case .off: return "合盖继续运行：关闭"
        case .enabling: return "合盖继续运行：正在开启…"
        case .on: return "合盖继续运行：已开启"
        case .external: return "合盖继续运行：系统已开启"
        case .awaitingApproval: return "合盖继续运行：等待授权"
        case .paused(let reason): return "合盖继续运行：已暂停（\(reason)）"
        case .failed: return "合盖继续运行：开启失败"
        }
    }
    var detail: String {
        switch self {
        case .checking: return "正在读取系统电源状态"
        case .off: return "合盖后屏幕关闭，Mac 将正常睡眠"
        case .enabling: return "正在应用系统睡眠策略"
        case .on: return "屏幕会关闭，Mac 与后台任务继续运行"
        case .external: return "由其他工具或系统设置开启，Yurain 不会擅自关闭"
        case .awaitingApproval: return "请先在系统设置中批准电源辅助程序"
        case .paused(let reason): return "因\(reason)已恢复正常睡眠"
        case .failed(let error): return error
        }
    }
}

struct LidContinuationSession: Identifiable, Codable, Equatable {
    let id: UUID
    let startedAt: Date
    var endedAt: Date?
    let source: String
    var endReason: String?

    var duration: TimeInterval {
        max(0, (endedAt ?? Date()).timeIntervalSince(startedAt))
    }
}

@MainActor
final class AppModel: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    @Published var ports: [PortSnapshot] = []
    @Published var guardActive = false
    @Published var manualGlobalGuard = false
    @Published var automaticGuardActive = false
    @Published var manualPreventLidSleep = false
    @Published var automaticPreventLidSleep = false
    @Published var lidContinuationState: LidContinuationState = .checking {
        didSet { recordLidStateTransition(from: oldValue, to: lidContinuationState) }
    }
    @Published var powerHelperAccess: PowerHelperAccess = .notRegistered
    @Published private(set) var onAC = true
    private var batteryPercentage: Int?
    @Published var launchAtLogin = false
    @Published var notificationStatus = "检查中…"
    @Published var guardPauseReason: String?
    @Published var lastActionError: String?
    @Published var updateState: UpdateState = .idle
    @Published private(set) var lidSessions: [LidContinuationSession] = []

    private let defaults = UserDefaults.standard
    private let lidSessionsKey = "lidContinuationSessions"
    private var activeLidSessionID: UUID?
    private let sleepGuard = PPKSleepGuard()
    private let powerHelper = PowerHelperClient()
    private var timer: Timer?
    private var usbObserver: PPKUSBObserver?
    private var lidObserver: PPKLidObserver?
    private let scanQueue = DispatchQueue(label: "app.yurain.hardware-scan", qos: .utility)
    private var refreshInFlight = false
    private var refreshPending = false
    private var menuVisible = false
    private var statusRightClickMonitor: Any?
    private var lastIdentities: Set<String>?
    private var lastDeviceNames: [String: String] = [:]
    private var lastConnectedDeviceInstances: Set<String>?
    private var settingsWindow: NSWindow?
    private var powerHelperApprovalTimer: Timer?
    private var lidPolicyInFlight = false
    private var lidPolicyGeneration = 0
    private var lastLidDesired: Bool?
    private var lastLidStateCheck = Date.distantPast
    private var lidSafetyPauseNotified = false
    private var lastLidClosed: Bool?
    private var lidDisplaySleepArmed = false
    private var updateCheckTask: URLSessionDataTask?
    private let updateCheckInterval: TimeInterval = 24 * 60 * 60
    private var guardedIdentities: Set<String> {
        get { Set(defaults.stringArray(forKey: "guardedDeviceIdentities") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "guardedDeviceIdentities") }
    }
    private var lidGuardedIdentities: Set<String> {
        get { Set(defaults.stringArray(forKey: "lidGuardedDeviceIdentities") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "lidGuardedDeviceIdentities") }
    }

    private func normalizedIdentityPart(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func legacyNumber(_ value: Substring) -> UInt32? {
        let text = String(value)
        return UInt32(text) ?? UInt32(text, radix: 16)
    }

    private func migratedIdentity(_ identity: String,
                                  devices: [[AnyHashable: Any]]) -> String? {
        let parts = identity.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              !normalizedIdentityPart(String(parts[2])).hasPrefix("serial:"),
              !normalizedIdentityPart(String(parts[2])).hasPrefix("name:"),
              let vendor = legacyNumber(parts[0]),
              let product = legacyNumber(parts[1]) else { return nil }

        let suffix = normalizedIdentityPart(String(parts[2]))
        guard !suffix.isEmpty else { return nil }
        let candidates = devices.filter { device in
            guard let rawVendor = device["vendor"] as? NSNumber,
                  let rawProduct = device["product"] as? NSNumber else { return false }
            return rawVendor.uint32Value == vendor && rawProduct.uint32Value == product
        }
        guard !candidates.isEmpty else { return nil }

        let exact = candidates.filter { device in
            let values = [
                device["serial"] as? String ?? "",
                (device["location"] as? NSNumber)?.stringValue ?? "",
                device["path"] as? String ?? "",
                device["identity"] as? String ?? ""
            ].map(normalizedIdentityPart)
            return values.contains(suffix)
        }
        let selected: [AnyHashable: Any]?
        if exact.count == 1 {
            selected = exact[0]
        } else if exact.isEmpty && candidates.count == 1 {
            selected = candidates[0]
        } else {
            selected = nil
        }
        guard let selected,
              let persistent = selected["persistentIdentity"] as? String,
              !persistent.isEmpty else { return nil }
        return persistent
    }

    private func migrateStoredIdentities(using devices: [[AnyHashable: Any]]) {
        func migrate(_ identities: Set<String>) -> Set<String> {
            var result = identities
            for identity in identities {
                if let replacement = migratedIdentity(identity, devices: devices), replacement != identity {
                    result.remove(identity)
                    result.insert(replacement)
                }
            }
            return result
        }

        let migratedGuards = migrate(guardedIdentities)
        if migratedGuards != guardedIdentities { guardedIdentities = migratedGuards }
        let migratedLidGuards = migrate(lidGuardedIdentities)
        if migratedLidGuards != lidGuardedIdentities { lidGuardedIdentities = migratedLidGuards }
    }

    var globalGuardRequested: Bool { manualGlobalGuard || automaticGuardActive }
    var guardStatusText: String {
        if guardActive { return onAC ? "已接电 · 保活中" : "电池供电 · 保活中" }
        if globalGuardRequested {
            if !onAC && acOnly { return "电池供电 · 保活暂停" }
            if guardPauseReason == "电量不高于 20%" { return "低电量 · 保活暂停" }
            if guardPauseReason != nil { return "保活启动失败" }
            return "正在开启保活…"
        }
        return onAC ? "已接电 · 保活关闭" : "电池供电 · 保活关闭"
    }
    var guardStatusPaused: Bool { globalGuardRequested && !guardActive && guardPauseReason != nil }
    var guardStatusStarting: Bool { globalGuardRequested && !guardActive && guardPauseReason == nil }
    var acOnly: Bool {
        get { defaults.object(forKey: "acOnly") == nil ? true : defaults.bool(forKey: "acOnly") }
        set { defaults.set(newValue, forKey: "acOnly"); applyGuardPolicy(); refresh() }
    }
    var batteryFloor: Bool {
        get { defaults.object(forKey: "batteryFloor") == nil ? true : defaults.bool(forKey: "batteryFloor") }
        set { defaults.set(newValue, forKey: "batteryFloor"); applyGuardPolicy(); refresh() }
    }
    var lidContinuationRequested: Bool { manualPreventLidSleep || automaticPreventLidSleep }

    private func reconcilePowerHelperRegistration() {
        guard powerHelper.access == .enabled else { return }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let key = "powerHelperRegistrationBuild"
        guard defaults.string(forKey: key) != build else { return }
        do {
            // SMAppService keeps the registered BundleProgram path. Re-register
            // once after an app/helper update so an approved daemon does not
            // continue pointing at a removed executable.
            try powerHelper.reregister()
            defaults.set(build, forKey: key)
        } catch {
            NSLog("电源辅助程序重新注册失败：%@", error.localizedDescription)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One-time migration from the earlier single-target design.
        let legacyTarget = defaults.string(forKey: "targetIdentity") ?? ""
        if defaults.object(forKey: "guardedDeviceIdentities") == nil, !legacyTarget.isEmpty {
            guardedIdentities = [legacyTarget]
        }
        defaults.removeObject(forKey: "targetIdentity")
        manualGlobalGuard = defaults.bool(forKey: "manualGlobalGuard")
        loadLidSessions()
        // The real state is owned by pmset, never by UserDefaults. Do not
        // restore the earlier assertion-based switch after an app update.
        defaults.removeObject(forKey: "preventLidSleep")
        reconcilePowerHelperRegistration()
        powerHelperAccess = powerHelper.access
        let notifications = UNUserNotificationCenter.current()
        notifications.delegate = self
        notifications.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { NSLog("通知授权失败：%@", error.localizedDescription) }
            else if !granted { NSLog("通知已被用户关闭") }
            Task { @MainActor in self.updateNotificationStatus() }
        }
        refresh()
        checkForUpdates()
        restartTimer()
        applyLidState(PPKLidClosed()?.boolValue)
        lidObserver = PPKLidObserver { [weak self] in
            let closed = PPKLidClosed()?.boolValue
            DispatchQueue.main.async { self?.applyLidState(closed) }
        }
        usbObserver = PPKUSBObserver { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        statusRightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            let windowClass = event.window.map { String(describing: type(of: $0)) } ?? ""
            guard windowClass.localizedCaseInsensitiveContains("status") else { return event }
            self?.showStatusContextMenu(for: event)
            return nil
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Approval is made by System Settings, not by Yurain. Re-read the
        // service as soon as the user returns instead of requiring a restart.
        refreshPowerHelperStatus()
        if lidContinuationRequested || lidContinuationState == .awaitingApproval {
            lastLidDesired = nil
            applyLidContinuationPolicy(forceCheck: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let statusRightClickMonitor { NSEvent.removeMonitor(statusRightClickMonitor) }
        powerHelperApprovalTimer?.invalidate()
        powerHelperApprovalTimer = nil
        try? sleepGuard.setActive(false)
        finishLidSession(reason: "应用退出")
        updateCheckTask?.cancel()
        powerHelper.disconnect()
    }

    private func showStatusContextMenu(for event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "关闭屏幕", action: #selector(contextDisplaySleep), keyEquivalent: "")
        menu.addItem(withTitle: globalGuardRequested ? "关闭保活" : "开启保活",
                     action: #selector(contextToggleGuard), keyEquivalent: "")
        menu.addItem(withTitle: lidContinuationState.active || lidContinuationRequested ? "关闭合盖继续运行" : "开启合盖继续运行",
                     action: #selector(contextToggleLidContinuation), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Yurain", action: #selector(contextQuit), keyEquivalent: "")
        for item in menu.items { item.target = self }
        if let view = event.window?.contentView { NSMenu.popUpContextMenu(menu, with: event, for: view) }
    }

    @objc private func contextDisplaySleep() { displaySleep() }
    @objc private func contextToggleGuard() { toggleGlobalGuard() }
    @objc private func contextToggleLidContinuation() { toggleLidContinuation() }
    @objc private func contextQuit() { NSApp.terminate(nil) }

    private func restartTimer() {
        timer?.invalidate()
        // USB notifications handle insertion/removal. Poll slowly in the
        // background and only use live telemetry cadence while the panel is open.
        let nextTimer = Timer(timeInterval: menuVisible ? 0.5 : 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshPowerHelperStatus()
                self.refresh()
            }
        }
        // MenuBarExtra enters event-tracking modes while its popover is open.
        // A default-mode timer pauses there, which made hot-plug look stale.
        RunLoop.main.add(nextTimer, forMode: .common)
        timer = nextTimer
    }

    private func refreshPowerHelperStatus() {
        let previous = powerHelperAccess
        let current = powerHelper.access
        powerHelperAccess = current

        if current == .enabled {
            powerHelperApprovalTimer?.invalidate()
            powerHelperApprovalTimer = nil
            if previous != .enabled {
                // Do not reuse a connection created while the daemon was still
                // awaiting approval; launchd may have invalidated that endpoint.
                if lidPolicyInFlight {
                    lidPolicyInFlight = false
                    lidPolicyGeneration &+= 1
                }
                powerHelper.disconnect()
            }
            if lidContinuationRequested && (previous != .enabled || lidContinuationState == .awaitingApproval) {
                lastLidDesired = nil
                if lastActionError?.hasPrefix("电源辅助程序授权失败") == true ||
                    lastActionError?.hasPrefix("合盖继续运行失败") == true {
                    lastActionError = nil
                }
                applyLidContinuationPolicy(forceCheck: true)
            } else if !lidContinuationRequested && lidContinuationState == .awaitingApproval {
                lidContinuationState = .off
            }
        } else if lidContinuationRequested && current == .requiresApproval {
            if previous == .enabled {
                if lidPolicyInFlight {
                    lidPolicyInFlight = false
                    lidPolicyGeneration &+= 1
                }
                powerHelper.disconnect()
            }
            lidContinuationState = .awaitingApproval
        } else if !lidContinuationRequested && lidContinuationState == .awaitingApproval {
            lidContinuationState = .off
        }
    }

    private func watchForPowerHelperApproval() {
        powerHelperApprovalTimer?.invalidate()
        let nextTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPowerHelperStatus() }
        }
        RunLoop.main.add(nextTimer, forMode: .common)
        powerHelperApprovalTimer = nextTimer
    }

    private func applyLidState(_ closed: Bool?) {
        guard let closed else { return }
        let wasClosed = lastLidClosed == true
        let shouldSleepDisplay = lidContinuationRequested && lidContinuationState == .on
        let justClosed = closed && !wasClosed
        let becameArmedWhileClosed = closed && shouldSleepDisplay && !lidDisplaySleepArmed
        lastLidClosed = closed
        lidDisplaySleepArmed = shouldSleepDisplay

        if closed && lidContinuationState.active {
            beginLidSessionIfNeeded()
        } else if wasClosed && !closed {
            finishLidSession(reason: "已开盖")
        }
        if shouldSleepDisplay && (justClosed || becameArmedWhileClosed) {
            displaySleep()
        }
    }

    func setMenuVisible(_ visible: Bool) {
        guard menuVisible != visible else { return }
        menuVisible = visible
        restartTimer()
        if visible { refresh() }
    }

    private func recordChanges(_ rows: [[AnyHashable: Any]]) {
        let names = rows.reduce(into: [String: String]()) { result, row in
            guard let identity = row["identity"] as? String else { return }
            result[identity] = row["detail"] as? String ?? identity
        }
        let current = Set(names.keys)
        // The first scan is a baseline, not a batch of newly attached devices.
        // This prevents false notifications/events every time the app launches.
        guard let previous = lastIdentities else { lastIdentities = current; lastDeviceNames = names; return }
        for id in current.subtracting(previous) {
            let name = names[id] ?? id
            notify("USB 设备已连接", name)
        }
        for id in previous.subtracting(current) {
            let name = lastDeviceNames[id] ?? id
            notify("USB 设备已断开", name)
        }
        lastIdentities = current
        lastDeviceNames = names
    }

    private func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                NSLog("未发送插拔通知：通知权限未开启")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title; content.body = body; content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    func updateNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status: String
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: status = "已开启"
            case .denied: status = "已关闭"
            case .notDetermined: status = "尚未授权"
            @unknown default: status = "未知"
            }
            Task { @MainActor in self.notificationStatus = status }
        }
    }

    func sendTestNotification() { notify("Yurain 通知测试", "插拔通知可以正常显示。") }

    func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    var currentAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
    }

    func checkForUpdates(force: Bool = false) {
        guard updateCheckTask == nil else { return }
        if !force,
           let lastCheck = defaults.object(forKey: "lastUpdateCheckAt") as? Date,
           Date().timeIntervalSince(lastCheck) < updateCheckInterval {
            return
        }

        updateState = .checking
        let currentVersion = currentAppVersion
        let task = GitHubUpdateChecker.shared.check { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.updateCheckTask = nil
                switch result {
                case .success(let release):
                    self.defaults.set(Date(), forKey: "lastUpdateCheckAt")
                    if UpdateVersion.isNewer(release.tagName, than: currentVersion) {
                        self.updateState = .available(version: UpdateVersion.displayName(release.tagName), url: release.url)
                    } else {
                        self.updateState = .upToDate(currentVersion)
                    }
                case .failure(let error):
                    self.updateState = .failed(error.localizedDescription)
                }
            }
        }
        updateCheckTask = task
    }

    func openUpdatePage() {
        guard case .available(_, let url) = updateState else { return }
        NSWorkspace.shared.open(url)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func refresh() {
        if refreshInFlight { refreshPending = true; return }
        refreshInFlight = true
        scanQueue.async { [weak self] in
            let scannedDevices = PPKScanUSBDevices()
            let scannedPorts = PPKPortSnapshotsWithDevices(scannedDevices)
            let power = PPKPowerState()
            DispatchQueue.main.async {
                self?.applyRefresh(devices: scannedDevices, portRows: scannedPorts, power: power)
            }
        }
    }

    private func applyGuardPolicy() {
        let batteryAllowed = !batteryFloor || onAC || (batteryPercentage ?? 100) > 20
        let allowed = (!acOnly || onAC) && batteryAllowed
        if globalGuardRequested && !allowed {
            guardPauseReason = !onAC && acOnly ? "当前使用电池" : "电量不高于 20%"
        } else {
            guardPauseReason = nil
        }
        do {
            try sleepGuard.setActive(globalGuardRequested && allowed)
            if lastActionError?.hasPrefix("保活启动失败") == true { lastActionError = nil }
        } catch {
            guardPauseReason = "启动失败"
            lastActionError = "保活启动失败：\(error.localizedDescription)"
        }
        guardActive = sleepGuard.isActive
        if globalGuardRequested && allowed && !guardActive && guardPauseReason == nil {
            guardPauseReason = "系统断言未生效"
        }
    }

    private func applyLidContinuationPolicy(forceCheck: Bool = false) {
        powerHelperAccess = powerHelper.access
        let batteryAllowed = !batteryFloor || onAC || (batteryPercentage ?? 100) > 20
        let allowed = (!acOnly || onAC) && batteryAllowed
        let desired = lidContinuationRequested && allowed

        if lidContinuationRequested && !allowed {
            let reason = !onAC && acOnly ? "当前使用电池" : "电量不高于 20%"
            lidContinuationState = .paused(reason)
            if !lidSafetyPauseNotified {
                notify("已恢复正常睡眠", "\(reason)，Yurain 已关闭合盖继续运行。")
                lidSafetyPauseNotified = true
            }
        } else {
            lidSafetyPauseNotified = false
        }

        guard powerHelperAccess == .enabled else {
            if lidPolicyInFlight {
                // An approval revocation or service removal can happen while
                // an XPC request is pending. Invalidate that request so it
                // cannot keep the next attempt locked in “正在开启”.
                lidPolicyInFlight = false
                lidPolicyGeneration &+= 1
                powerHelper.disconnect()
            }
            lastLidDesired = nil
            if lidContinuationRequested {
                lidContinuationState = powerHelperAccess == .requiresApproval ? .awaitingApproval : .failed("辅助程序尚未授权")
            } else {
                lidContinuationState = .off
            }
            return
        }
        guard !lidPolicyInFlight else { return }

        if lastLidDesired == desired {
            if desired { powerHelper.heartbeat() }
            guard forceCheck || Date().timeIntervalSince(lastLidStateCheck) >= 3 else { return }
            lidPolicyInFlight = true
            lastLidStateCheck = Date()
            let requestGeneration = lidPolicyGeneration
            powerHelper.getSleepDisabled { [weak self] active, owned, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard self.lidPolicyGeneration == requestGeneration else {
                        self.lidPolicyInFlight = false
                        self.lastLidDesired = nil
                        self.applyLidContinuationPolicy(forceCheck: true)
                        return
                    }
                    self.lidPolicyInFlight = false
                    if let error { self.lidContinuationState = .failed(error); self.lastLidDesired = nil }
                    else if active { self.lidContinuationState = owned ? .on : .external }
                    else if self.lidContinuationRequested && !allowed { self.lidContinuationState = .paused(!self.onAC && self.acOnly ? "当前使用电池" : "电量不高于 20%") }
                    else if self.lidContinuationRequested {
                        self.lidContinuationState = .off
                        self.lastLidDesired = nil
                        self.applyLidContinuationPolicy(forceCheck: true)
                    }
                    else { self.lidContinuationState = .off }
                }
            }
            return
        }

        lidPolicyInFlight = true
        if desired { lidContinuationState = .enabling }
        let requestGeneration = lidPolicyGeneration
        powerHelper.setSleepDisabled(desired) { [weak self] active, owned, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.lidPolicyGeneration == requestGeneration else {
                    self.lidPolicyInFlight = false
                    self.lastLidDesired = nil
                    self.applyLidContinuationPolicy(forceCheck: true)
                    return
                }
                self.lidPolicyInFlight = false
                self.lastLidStateCheck = Date()
                if let error {
                    self.lastLidDesired = nil
                    self.lidContinuationState = .failed(error)
                    self.lastActionError = "合盖继续运行失败：\(error)"
                } else {
                    self.lastLidDesired = desired
                    if active { self.lidContinuationState = owned ? .on : .external }
                    else if self.lidContinuationRequested && !allowed { self.lidContinuationState = .paused(!self.onAC && self.acOnly ? "当前使用电池" : "电量不高于 20%") }
                    else { self.lidContinuationState = .off }
                    if self.lastActionError?.hasPrefix("电源辅助程序授权失败") == true ||
                        self.lastActionError?.hasPrefix("合盖继续运行失败") == true {
                        self.lastActionError = nil
                    }
                }
            }
        }
    }

    private func applyRefresh(devices scannedDevices: [[AnyHashable: Any]],
                              portRows rawPortRows: [[AnyHashable: Any]],
                              power: [AnyHashable: Any]) {
        refreshInFlight = false
        migrateStoredIdentities(using: scannedDevices)
        let savedGuards = guardedIdentities
        let savedLidGuards = lidGuardedIdentities
        ports = rawPortRows.compactMap { row in
            let kind = row["kind"] as? String ?? "usb-c"
            let number = (row["displayIndex"] as? NSNumber)?.intValue ?? (row["portNumber"] as? NSNumber)?.intValue ?? 0
            let persistentIdentity = row["devicePersistentIdentity"] as? String ?? ""
            let deviceVendor = (row["deviceVendor"] as? NSNumber)?.intValue ?? 0
            let deviceProduct = (row["deviceProduct"] as? NSNumber)?.intValue ?? 0
            let deviceSerial = row["deviceSerial"] as? String ?? ""
            let hpmName = (row["deviceName"] as? String ?? "").lowercased()
            // HPM transport nodes can remain stale briefly after hot-plug. A
            // device is live only when the independent IOUSBHostDevice scan
            // confirms the same serial, or (without serial) VID/PID + name.
            let deviceLive = scannedDevices.contains { device in
                let rawVendor = (device["vendor"] as? NSNumber)?.intValue ?? -1
                let rawProduct = (device["product"] as? NSNumber)?.intValue ?? -1
                let rawSerial = device["serial"] as? String ?? ""
                let rawName = (device["name"] as? String ?? "").lowercased()
                guard rawVendor == deviceVendor && rawProduct == deviceProduct else { return false }
                if !deviceSerial.isEmpty { return rawSerial == deviceSerial }
                return !hpmName.isEmpty && rawName == hpmName
            }
            let portID = kind == "magsafe" ? "magsafe" : "usb-c-\(number)"
            let rawRole = row["role"] as? String ?? "unknown"
            return PortSnapshot(
                id: portID, kind: kind, number: number,
                connected: (row["connected"] as? NSNumber)?.boolValue ?? false,
                role: rawRole, deviceName: row["deviceName"] as? String ?? "",
                devicePersistentIdentity: persistentIdentity,
                hasUSBData: (row["hasUSBData"] as? NSNumber)?.boolValue ?? false,
                hasThunderbolt: (row["hasThunderbolt"] as? NSNumber)?.boolValue ?? false,
                hasDisplayPort: (row["hasDisplayPort"] as? NSNumber)?.boolValue ?? false,
                isPowerSink: (row["isPowerSink"] as? NSNumber)?.boolValue ?? (rawRole == "power-input"),
                isPowerSource: (row["isPowerSource"] as? NSNumber)?.boolValue ?? false,
                protocols: row["protocols"] as? String ?? "",
                speedText: row["speedText"] as? String ?? "", orientation: row["orientation"] as? String ?? "未知",
                actualVoltage: (row["actualVoltageV"] as? NSNumber)?.doubleValue ?? 0,
                actualCurrent: (row["actualCurrentA"] as? NSNumber)?.doubleValue ?? 0,
                actualPower: (row["actualPowerW"] as? NSNumber)?.doubleValue ?? 0,
                configuredVoltage: (row["configuredVoltageV"] as? NSNumber)?.doubleValue ?? 0,
                configuredCurrent: (row["configuredCurrentA"] as? NSNumber)?.doubleValue ?? 0,
                ratedPower: (row["adapterRatedW"] as? NSNumber)?.doubleValue ?? 0,
                overcurrent: (row["overcurrent"] as? NSNumber)?.intValue ?? 0,
                cableSummary: row["cableSummary"] as? String ?? "",
                cableDetails: row["cableDetails"] as? String ?? "暂无线缆详细数据。",
                deviceLive: deviceLive,
                guarded: deviceLive && savedGuards.contains(persistentIdentity),
                lidGuarded: deviceLive && savedLidGuards.contains(persistentIdentity))
        }
        recordChanges(scannedDevices)
        onAC = (power["ac"] as? NSNumber)?.boolValue ?? true
        batteryPercentage = (power["percentage"] as? NSNumber)?.intValue
        let connectedInstances = Set(ports.filter { $0.connected && $0.deviceLive && !$0.devicePersistentIdentity.isEmpty }
            .map { "\($0.id)|\($0.devicePersistentIdentity)" })
        let liveGuarded = ports.filter { $0.connected && $0.deviceLive && savedGuards.contains($0.devicePersistentIdentity) }
        let liveLidGuarded = ports.filter { $0.connected && $0.deviceLive && savedLidGuards.contains($0.devicePersistentIdentity) }
        if let previous = lastConnectedDeviceInstances {
            let inserted = connectedInstances.subtracting(previous)
            if liveGuarded.contains(where: { inserted.contains("\($0.id)|\($0.devicePersistentIdentity)") }) {
                automaticGuardActive = true
            }
            if liveLidGuarded.contains(where: { inserted.contains("\($0.id)|\($0.devicePersistentIdentity)") }) {
                automaticPreventLidSleep = true
            }
            if liveGuarded.isEmpty { automaticGuardActive = false }
            if liveLidGuarded.isEmpty { automaticPreventLidSleep = false }
        } else {
            automaticGuardActive = !liveGuarded.isEmpty
            automaticPreventLidSleep = !liveLidGuarded.isEmpty
        }
        lastConnectedDeviceInstances = connectedInstances
        applyGuardPolicy()
        applyLidContinuationPolicy()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if refreshPending { refreshPending = false; refresh() }
    }

    func showSettings() {
        updateNotificationStatus()
        if let window = settingsWindow { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let controller = NSHostingController(rootView: SettingsView(model: self))
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.title = "Yurain 设置"; window.styleMask = [.titled, .closable]
        let fixedSize = NSSize(width: 460, height: 680)
        window.contentMinSize = fixedSize; window.contentMaxSize = fixedSize
        window.setContentSize(fixedSize); window.center(); window.isReleasedWhenClosed = false
        settingsWindow = window; window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func toggleGuard(for identity: String) {
        guard !identity.isEmpty else { return }
        var saved = guardedIdentities
        if saved.contains(identity) { saved.remove(identity) } else { saved.insert(identity) }
        guardedIdentities = saved
        refresh()
    }

    func toggleLidGuard(for identity: String) {
        guard !identity.isEmpty else { return }
        var saved = lidGuardedIdentities
        if saved.contains(identity) {
            saved.remove(identity)
        } else {
            guard powerHelper.access == .enabled || requestPowerHelperAuthorization() else { return }
            saved.insert(identity)
        }
        lidGuardedIdentities = saved
        refresh()
    }

    func toggleLidContinuation() {
        if lidContinuationState == .external {
            lastActionError = "合盖继续运行由其他工具或系统设置开启，Yurain 不会擅自关闭它。"
            return
        }
        if lidContinuationState.active || lidContinuationRequested {
            manualPreventLidSleep = false
            automaticPreventLidSleep = false
            lidPolicyGeneration &+= 1
            lastLidDesired = nil
            applyLidContinuationPolicy(forceCheck: true)
            return
        }
        manualPreventLidSleep = true
        lidPolicyGeneration &+= 1
        if powerHelper.access == .enabled {
            lastLidDesired = nil
            applyLidContinuationPolicy(forceCheck: true)
        } else {
            requestPowerHelperAuthorization()
        }
    }

    @discardableResult
    func requestPowerHelperAuthorization() -> Bool {
        if !defaults.bool(forKey: "didExplainLidContinuationRisk") {
            let alert = NSAlert()
            alert.messageText = "允许合盖后继续运行？"
            alert.informativeText = "开启后屏幕仍会关闭，但 Mac 不会进入系统睡眠，后台任务会继续运行。请勿在开启时将 Mac 放入包内，以免持续发热和耗电。系统将要求管理员批准 Yurain 电源辅助程序。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "继续授权")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else {
                manualPreventLidSleep = false
                return false
            }
            defaults.set(true, forKey: "didExplainLidContinuationRisk")
        }
        do {
            let currentAccess = powerHelper.access
            if currentAccess != .enabled && currentAccess != .requiresApproval {
                try powerHelper.register()
            }
            powerHelperAccess = powerHelper.access
            if powerHelperAccess != .enabled {
                lidContinuationState = .awaitingApproval
                watchForPowerHelperApproval()
                powerHelper.openApprovalSettings()
                lastActionError = "请在“系统设置 → 通用 → 登录项与扩展”中允许 Yurain 电源辅助程序，然后返回 Yurain。"
            } else {
                lastLidDesired = nil
                applyLidContinuationPolicy(forceCheck: true)
            }
            return true
        } catch {
            powerHelperAccess = powerHelper.access
            // macOS can finish approving and bootstrapping the daemon while
            // register() is returning an authorization error. Trust the final
            // service status instead of leaving a stale failure in the UI.
            if powerHelperAccess == .enabled {
                lastActionError = nil
                lastLidDesired = nil
                applyLidContinuationPolicy(forceCheck: true)
                return true
            }
            if powerHelperAccess == .requiresApproval {
                lidContinuationState = .awaitingApproval
                watchForPowerHelperApproval()
                powerHelper.openApprovalSettings()
                lastActionError = "请在“系统设置 → 通用 → 登录项与扩展”中允许 Yurain 电源辅助程序，然后返回 Yurain。"
                return true
            }
            lidContinuationState = .failed(error.localizedDescription)
            lastActionError = "电源辅助程序授权失败：\(error.localizedDescription)"
            return false
        }
    }

    func refreshLidContinuationState() {
        lastLidDesired = nil
        applyLidContinuationPolicy(forceCheck: true)
    }

    func toggleGlobalGuard() {
        if globalGuardRequested {
            manualGlobalGuard = false
            automaticGuardActive = false
        } else {
            manualGlobalGuard = true
        }
        defaults.set(manualGlobalGuard, forKey: "manualGlobalGuard")
        applyGuardPolicy()
        refresh()
    }

    func disableGuard() {
        manualGlobalGuard = false
        automaticGuardActive = false
        defaults.set(false, forKey: "manualGlobalGuard")
        applyGuardPolicy()
        refresh()
    }

    func toggleLaunchAtLogin() {
        do {
            if launchAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { NSAlert(error: error).runModal() }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func displaySleep() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        task.terminationHandler = { [weak self] process in
            guard process.terminationStatus != 0 else { return }
            DispatchQueue.main.async { self?.lastActionError = "熄屏失败：pmset 返回状态 \(process.terminationStatus)" }
        }
        do { try task.run() }
        catch { lastActionError = "熄屏失败：\(error.localizedDescription)" }
    }

    func clearActionError() { lastActionError = nil }

    var hasActiveLidSession: Bool { activeLidSessionID != nil }

    func clearLidSessions() {
        guard activeLidSessionID == nil else { return }
        lidSessions.removeAll()
        persistLidSessions()
    }

    private func loadLidSessions() {
        guard let data = defaults.data(forKey: lidSessionsKey),
              var saved = try? JSONDecoder().decode([LidContinuationSession].self, from: data) else { return }
        var recoveredInterruptedSession = false
        let now = Date()
        for index in saved.indices where saved[index].endedAt == nil {
            saved[index].endedAt = now
            saved[index].endReason = "上次会话未正常结束"
            recoveredInterruptedSession = true
        }
        lidSessions = Array(saved.prefix(50))
        if recoveredInterruptedSession { persistLidSessions() }
    }

    private func persistLidSessions() {
        guard let data = try? JSONEncoder().encode(lidSessions) else { return }
        defaults.set(data, forKey: lidSessionsKey)
    }

    private func recordLidStateTransition(from oldState: LidContinuationState,
                                          to newState: LidContinuationState) {
        guard oldState != newState else { return }
        if !oldState.active && newState.active {
            if lastLidClosed == true { beginLidSessionIfNeeded() }
        } else if oldState.active && !newState.active {
            finishLidSession(reason: lidSessionEndReason(for: newState))
        }
    }

    private func lidSessionSource() -> String {
        var parts: [String] = []
        if manualPreventLidSleep { parts.append("手动开启") }
        if automaticPreventLidSleep {
            let names = ports.filter { $0.connected && $0.deviceLive && $0.lidGuarded }
                .map { $0.deviceName.isEmpty ? "设备规则" : $0.deviceName }
            parts.append(names.isEmpty ? "设备规则" : "设备规则：\(names.joined(separator: "、"))")
        }
        if parts.isEmpty { return "其他工具或系统设置" }
        return parts.joined(separator: " + ")
    }

    private func beginLidSessionIfNeeded() {
        guard activeLidSessionID == nil, lidContinuationState.active else { return }
        let record = LidContinuationSession(id: UUID(), startedAt: Date(), endedAt: nil,
                                            source: lidSessionSource(), endReason: nil)
        activeLidSessionID = record.id
        lidSessions.insert(record, at: 0)
        if lidSessions.count > 50 { lidSessions.removeLast() }
        persistLidSessions()
    }

    private func finishLidSession(reason: String) {
        guard let id = activeLidSessionID,
              let index = lidSessions.firstIndex(where: { $0.id == id }) else {
            activeLidSessionID = nil
            return
        }
        lidSessions[index].endedAt = Date()
        lidSessions[index].endReason = reason
        activeLidSessionID = nil
        persistLidSessions()
    }

    private func lidSessionEndReason(for state: LidContinuationState) -> String {
        switch state {
        case .off: return lastLidClosed == true ? "运行条件结束" : "已关闭"
        case .paused(let reason): return "安全策略暂停：\(reason)"
        case .awaitingApproval: return "等待授权"
        case .failed(let error): return "失败：\(error)"
        case .checking: return "状态检查中断"
        case .enabling: return "重新应用策略"
        case .on, .external: return "状态变化"
        }
    }

}

struct PortCard: View {
    let port: PortSnapshot
    @ObservedObject var model: AppModel
    let showCable: () -> Void
    var displayTitle: String {
        if port.kind == "magsafe" {
            let device = port.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedDevice = device.components(separatedBy: .whitespacesAndNewlines).joined().lowercased()
            if normalizedDevice == "pdcharger" || normalizedDevice == "pdchanger" { return "MagSafe - 充电中" }
            return device.isEmpty ? "MagSafe" : "MagSafe - \(device)"
        }
        let device = port.deviceName.isEmpty ? "" : " - \(port.deviceName)"
        return "Port\(port.number) (USB‑C)\(device)"
    }
    var accent: Color {
        if port.role == "power-input" { return .blue }
        if port.role == "external" { return .green }
        return port.connected ? .orange : .secondary
    }
    var roleText: String {
        if port.role == "power-input" {
            let extras = [port.hasUSBData ? "USB 数据" : nil, port.hasThunderbolt ? "雷雳" : nil,
                          port.hasDisplayPort ? "显示" : nil].compactMap { $0 }
            return extras.isEmpty ? "Mac 充电输入" : "Mac 充电输入 + \(extras.joined(separator: " + "))"
        }
        if port.role == "external" {
            if port.isPowerSink { return "外接设备 + 电源输入候选" }
            if port.isPowerSource { return "外接设备 · Mac 向其供电" }
            return "外接设备"
        }
        if port.isPowerSink { return "电源输入候选（当前来源未确定）" }
        return "已连接，角色未确定"
    }
    var icon: String {
        if port.kind == "magsafe" { return "battery.100percent.bolt" }
        if port.role == "power-input" { return "bolt.circle.fill" }
        if port.role == "external" { return "cable.connector" }
        return "circle.dashed"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon).font(.title2).foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle).font(.headline).lineLimit(1)
                    if port.connected {
                        HStack(spacing: 6) {
                            Text(roleText).font(.caption).foregroundStyle(accent)
                            if port.deviceLive && !port.devicePersistentIdentity.isEmpty && (port.hasUSBData || port.hasThunderbolt) {
                                Button { model.toggleGuard(for: port.devicePersistentIdentity) } label: {
                                    Label("插入时防睡眠", systemImage: port.guarded ? "checkmark.circle.fill" : "circle")
                                        .font(.caption2).foregroundStyle(port.guarded ? .green : .secondary)
                                }
                                .buttonStyle(.plain)
                                .help(port.guarded ? "取消此设备插入时自动防止睡眠" : "此设备插入时自动防止睡眠")
                                Button { model.toggleLidGuard(for: port.devicePersistentIdentity) } label: {
                                    Label("插入时合盖不休眠", systemImage: port.lidGuarded ? "checkmark.circle.fill" : "circle")
                                        .font(.caption2).foregroundStyle(port.lidGuarded ? .green : .secondary)
                                }
                                .buttonStyle(.plain)
                                .help(port.lidGuarded ? "点击取消此设备插入时自动开启合盖不休眠" : "点击设置此设备插入时自动开启合盖不休眠")
                            }
                        }
                    } else {
                        Label("端口未连接", systemImage: "cable.connector")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Circle().fill(port.connected ? accent : Color.secondary.opacity(0.35)).frame(width: 9, height: 9)
            }
            if port.role == "power-input" {
                HStack(spacing: 18) {
                    Metric(value: port.actualPower > 0 ? String(format: "%.1f W", port.actualPower) : "—", label: "当前输入")
                    Metric(value: port.ratedPower > 0 ? String(format: "%.0f W", port.ratedPower) : "—", label: "充电器额定")
                    Metric(value: port.actualVoltage > 0 ? String(format: "%.2f V", port.actualVoltage) : "—", label: "输入电压")
                    Metric(value: port.actualCurrent > 0 ? String(format: "%.2f A", port.actualCurrent) : "—", label: "输入电流")
                }
            } else if port.role == "external" {
                HStack(spacing: 18) {
                    Metric(value: port.actualPower > 0 ? String(format: "%.2f W", port.actualPower) : "未公开", label: "Mac 输出")
                    Metric(value: port.actualVoltage > 0 ? String(format: "%.2f V", port.actualVoltage) : "—", label: "端口电压")
                    Metric(value: port.actualCurrent > 0 ? String(format: "%.3f A", port.actualCurrent) : "—", label: "端口电流")
                }
            } else if port.connected {
                Text("检测到 CC 连接，但系统没有公开足够信息来判定数据或供电角色。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if port.kind == "usb-c" && port.connected {
                let connection = (port.hasUSBData || port.hasThunderbolt)
                    ? "速率：\(port.speedText.isEmpty ? "未公开" : port.speedText) · 协议：\(port.protocols.isEmpty ? "未公开" : port.protocols) · 插头：\(port.orientation)"
                    : "协议：\(port.protocols.isEmpty ? "未公开" : port.protocols) · 插头：\(port.orientation)"
                let negotiated = port.role == "power-input" && port.configuredVoltage > 0
                    ? String(format: "协商上限 %.0f V / %.2f A · ", port.configuredVoltage, port.configuredCurrent)
                    : ""
                let connectionText = negotiated + connection
                Text(connectionText)
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if port.connected {
                Button(action: showCable) {
                    HStack {
                        Image(systemName: port.kind == "magsafe" ? "powerplug" : "cable.connector")
                        Text(port.cableSummary.isEmpty ? (port.connected ? "线缆信息暂不可用" : "端口未连接") : port.cableSummary).lineLimit(2)
                        Spacer(); Image(systemName: "chevron.right")
                    }
                        .font(.caption2).foregroundStyle(.secondary)
                }.buttonStyle(.plain).help("点击查看连接、线缆和供电参数")
            }
            if port.overcurrent > 0 { Label("记录到 \(port.overcurrent) 次过流", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(accent.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.28)))
    }
}

struct CableDetailView: View {
    let port: PortSnapshot
    let goBack: () -> Void

    struct Item: Identifiable {
        let id = UUID()
        let key: String
        let value: String
    }

    private var items: [Item] {
        port.cableDetails.components(separatedBy: .newlines).compactMap { source in
            let line = source.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line != "E‑Marker / SOP′", line != "Discover Identity VDO：" else { return nil }
            guard let split = line.firstIndex(of: "：") else { return Item(key: "信息", value: line) }
            let key = String(line[..<split]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: split)...]).trimmingCharacters(in: .whitespaces)
            return Item(key: key, value: value.isEmpty ? "—" : value)
        }
    }

    private func value(_ key: String) -> String? { items.first { $0.key == key }?.value }

    private var vendorDescription: String {
        guard let vid = value("Vendor ID"), vid != "0x0000" else { return "系统未公开" }
        if let maker = value("制造商") { return "\(maker)（\(vid)）" }
        return "系统未返回制造商名称（\(vid)）"
    }

    private var certificationDescription: String? {
        guard let raw = value("USB‑IF 认证状态 XID") else { return nil }
        let xid = raw.components(separatedBy: "（").first?.uppercased() ?? raw.uppercased()
        if xid == "0X00000000" { return "未声明 USB‑IF 认证 ID（认证为自愿项目）" }
        return "USB‑IF 认证 ID：\(xid)（未核验登记信息）"
    }

    private var conclusions: [String] {
        if port.kind == "magsafe" {
            var rows = ["连接类型：MagSafe", "已连接设备：\(port.deviceName.isEmpty ? "电源适配器" : port.deviceName)"]
            if port.ratedPower > 0 { rows.append(String(format: "充电器额定功率：%.0f W", port.ratedPower)) }
            if port.configuredVoltage > 0 { rows.append(String(format: "当前协商：%.0f V @ %.2f A（%.0f W）", port.configuredVoltage, port.configuredCurrent, port.configuredVoltage * port.configuredCurrent)) }
            if port.actualPower > 0 { rows.append(String(format: "实时输入：%.2f W", port.actualPower)) }
            rows.append("MagSafe 不使用 USB‑C E‑Marker，因此没有 VID、XID 或 Cable VDO")
            return rows
        }
        var rows: [String] = []
        let connectedName = port.deviceName.isEmpty ? (port.role == "power-input" ? "电源适配器" : "USB‑C 设备") : port.deviceName
        rows.append("已连接设备：\(connectedName)")
        if !port.connected {
            rows.append("端口未连接")
        } else if port.cableSummary.contains("未检测到 E‑Marker") {
            rows.append("已连接，但未发现 E‑Marker（普通 3 A / 60 W 线缆常见）")
        } else if port.cableDetails.contains("系统未返回") || port.cableSummary.contains("暂不可用") {
            rows.append("已连接，线缆身份信息暂不可用")
        } else {
            rows.append("线缆带有 E‑Marker 芯片，会声明自身能力")
        }
        if let speed = value("数据能力") { rows.append("线缆速度：\(speed)") }
        else if !port.speedText.isEmpty { rows.append("当前数据速度：\(port.speedText)") }
        if let current = value("额定电流"), let power = value("额定功率") { rows.append("线缆额定能力：\(current)，\(power)") }
        rows.append("线缆制造商：\(vendorDescription)")
        if let certificationDescription { rows.append(certificationDescription) }
        if let check = value("一致性检查") { rows.append("声明一致性：\(check)") }
        if port.configuredVoltage > 0 {
            rows.append(String(format: "当前协商：%.0f V @ %.2f A（%.0f W）", port.configuredVoltage, port.configuredCurrent, port.configuredVoltage * port.configuredCurrent))
        } else if port.actualVoltage > 0 {
            rows.append(String(format: "当前传输：%.2f V @ %.3f A（%.2f W）", port.actualVoltage, port.actualCurrent, port.actualPower))
        }
        return rows
    }

    private func section(_ title: String, icon: String, keys: Set<String>) -> some View {
        let rows = items.filter { keys.contains($0.key) }
        return GroupBox {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(item.key).foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        Text(item.value).fontWeight(.medium).multilineTextAlignment(.trailing).textSelection(.enabled)
                    }.padding(.vertical, 7)
                    if index < rows.count - 1 { Divider() }
                }
            }.padding(4)
        } label: { Label(title, systemImage: icon).font(.headline) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Button(action: goBack) { Image(systemName: "chevron.left"); Text("端口状态") }.buttonStyle(.plain)
                Spacer()
                Text(port.kind == "magsafe" ? "MagSafe" : "Port\(port.number) (USB‑C)").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Image(systemName: "cable.connector.horizontal").font(.system(size: 26)).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text("线缆详情").font(.title2).fontWeight(.semibold)
                    Text(port.cableSummary).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            ScrollView {
                VStack(spacing: 14) {
                    GroupBox("能力摘要") {
                        VStack(alignment: .leading, spacing: 9) {
                            ForEach(conclusions, id: \.self) { line in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Circle().fill(Color.secondary).frame(width: 4, height: 4)
                                    Text(line).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                }
                            }
                        }.padding(5)
                    }
                    if port.kind == "magsafe" {
                        section("充电信息", icon: "bolt.fill", keys: ["充电器", "额定功率", "协商电压", "协商电流", "实时输入", "说明"])
                    } else {
                        section("基本信息", icon: "info.circle", keys: ["类型", "制造商", "Vendor ID", "Product ID", "bcdDevice", "PD 规范版本"])
                        section("额定能力", icon: "bolt.fill", keys: ["额定电流", "额定功率", "数据能力", "EPR", "Cable VDO 版本", "一致性检查"])
                        section("认证与 VDO", icon: "checkmark.seal", keys: ["USB‑IF 认证状态 XID", "Discover Identity", "VDO 1", "VDO 2", "VDO 3", "VDO 4", "VDO 5", "VDO 6"])
                        section("当前连接", icon: "point.3.connected.trianglepath.dotted", keys: ["活动协议", "插头方向", "过流计数", "连接计数"])
                    }
                }.padding(.trailing, 4)
            }
        }.padding(16).frame(width: 460, height: 620)
    }
}

struct Metric: View {
    let value: String
    let label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.system(.body, design: .rounded)).fontWeight(.semibold)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct MenuPanel: View {
    @ObservedObject var model: AppModel
    @State private var selectedCablePortID: String?

    private var lidColor: Color {
        switch model.lidContinuationState {
        case .on, .external: return .green
        case .enabling, .checking: return .blue
        case .awaitingApproval, .paused: return .orange
        case .failed: return .red
        case .off: return .secondary
        }
    }

    private var lidIcon: String {
        switch model.lidContinuationState {
        case .on, .external: return "laptopcomputer.and.arrow.down"
        case .enabling, .checking: return "hourglass"
        case .awaitingApproval, .paused: return "exclamationmark.shield"
        case .failed: return "xmark.circle"
        case .off: return "laptopcomputer"
        }
    }

    private var lidStatus: String {
        switch model.lidContinuationState {
        case .checking: return "检查中"
        case .off: return "已关闭"
        case .enabling: return "正在开启"
        case .on: return "已开启"
        case .external: return "系统已开启"
        case .awaitingApproval: return "等待授权"
        case .paused: return "已暂停"
        case .failed: return "失败"
        }
    }

    private var guardColor: Color {
        if model.guardActive { return .green }
        if model.guardStatusPaused { return .orange }
        if model.guardStatusStarting { return .blue }
        return .secondary
    }

    private var guardIcon: String {
        if model.guardActive { return "moon.zzz.fill" }
        if model.guardStatusPaused { return "pause.circle.fill" }
        if model.guardStatusStarting { return "hourglass" }
        return "moon.zzz"
    }

    var body: some View {
        Group {
            if let selectedCablePortID,
               let port = model.ports.first(where: { $0.id == selectedCablePortID }) {
                CableDetailView(port: port) { self.selectedCablePortID = nil }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("运行控制").font(.title3).fontWeight(.semibold)
                    Spacer()
                    Text(model.onAC ? "已接通电源" : "电池供电")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Button { model.toggleGlobalGuard() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: guardIcon).font(.title3).foregroundStyle(guardColor).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("防止自动睡眠").font(.subheadline).fontWeight(.medium)
                            Text("避免闲置导致睡眠；合盖仍会正常睡眠")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(model.guardActive ? "已开启" : (model.globalGuardRequested ? "已暂停" : "已关闭"))
                            .font(.caption).foregroundStyle(guardColor)
                    }
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 9).fill(guardColor.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(guardColor.opacity(0.22)))
                }
                .buttonStyle(.plain)
                .help("只控制当前防止自动睡眠状态，不修改设备自动规则")

                Button { model.toggleLidContinuation() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: lidIcon).font(.title3).foregroundStyle(lidColor).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("合盖继续运行").font(.subheadline).fontWeight(.medium)
                            Text("合盖自动关闭屏幕；Mac 与后台任务继续运行")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(lidStatus)
                            .font(.caption).foregroundStyle(lidColor)
                    }
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 9).fill(lidColor.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(lidColor.opacity(0.22)))
                }
                .buttonStyle(.plain)
                .help("合盖后屏幕会关闭，但 Mac 和后台任务继续运行")

                Text("端口状态").font(.headline).padding(.top, 2)

                ForEach(model.ports) { port in
                    PortCard(port: port, model: model) { selectedCablePortID = port.id }
                }

                Divider()
                if let error = model.lastActionError {
                    HStack(alignment: .firstTextBaseline) {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                        Spacer(); Button("关闭") { model.clearActionError() }.buttonStyle(.plain)
                    }
                }
                HStack { Button("立即关闭屏幕") { model.displaySleep() }; Button("设置…") { model.showSettings() }; Spacer(); Button("退出") { NSApp.terminate(nil) } }
                }
                .padding(14)
                .frame(width: 460)
            }
        }
        .onAppear { model.setMenuVisible(true) }
        .onDisappear { model.setMenuVisible(false) }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel

    private func boolBinding(_ get: @escaping () -> Bool,
                             _ set: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(get: get, set: set)
    }

    private func durationText(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration))
        if seconds < 60 { return "不到 1 分钟" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        return remainingMinutes == 0 ? "\(hours) 小时" : "\(hours) 小时 \(remainingMinutes) 分钟"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("运行条件") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("仅接通电源时允许防睡眠功能", isOn: boolBinding({ model.acOnly }, { model.acOnly = $0 }))
                        Toggle("电量 ≤ 20% 时恢复正常睡眠", isOn: boolBinding({ model.batteryFloor }, { model.batteryFloor = $0 }))
                        Text("同时作用于“防止自动睡眠”和“合盖继续运行”。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(6)
                }
                GroupBox("合盖后继续运行") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.lidContinuationState.text)
                                Text("电源辅助程序：\(model.powerHelperAccess.description)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.powerHelperAccess == .enabled {
                                Button(model.lidContinuationState.active || model.lidContinuationRequested ? "关闭" : "开启") {
                                    model.toggleLidContinuation()
                                }
                            } else {
                                Button("授权…") { model.requestPowerHelperAuthorization() }
                            }
                            Button("刷新") { model.refreshLidContinuationState() }
                        }
                        Text(model.lidContinuationState.detail)
                            .font(.caption).foregroundStyle(.secondary)
                        Text("合盖后屏幕会关闭，但 Mac 和后台任务继续运行。此功能会停用所有系统睡眠；不要在开启时将 Mac 放入包内，以免持续发热。")
                            .font(.caption).foregroundStyle(.orange)
                        Text("设备旁的“插入时合盖不休眠”只保存自动规则，不代表当前系统状态。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(6)
                }
                GroupBox("合盖运行记录") {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text("记录实际合盖期间的运行时段")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("清除记录") { model.clearLidSessions() }
                                .disabled(model.lidSessions.isEmpty || model.hasActiveLidSession)
                        }
                        if model.lidSessions.isEmpty {
                            Text("暂无记录。启用合盖继续运行并合上屏幕后，会自动记录。")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            ForEach(model.lidSessions.prefix(8)) { session in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: session.endedAt == nil ? "circle.fill" : "clock")
                                        .font(.caption).foregroundStyle(session.endedAt == nil ? .green : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(session.startedAt.formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption)
                                        Text(session.source)
                                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text(session.endedAt == nil ? "进行中" : durationText(session.duration))
                                            .font(.caption).fontWeight(.medium)
                                        if let endReason = session.endReason {
                                            Text(endReason).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        Text("记录仅保存在本机；如果应用异常退出，下次启动会将未结束记录标记为中断。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }.padding(6)
                }
                GroupBox("应用") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("开机自动启动", isOn: Binding(get: { model.launchAtLogin }, set: { _ in model.toggleLaunchAtLogin() }))
                        HStack {
                            Text("插拔通知：\(model.notificationStatus)")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("测试") { model.sendTestNotification() }
                            if model.notificationStatus != "已开启" {
                                Button("系统设置…") { model.openNotificationSettings() }
                            }
                        }
                    }.padding(6)
                }
                GroupBox("软件更新") {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("当前版本：\(model.currentAppVersion)").font(.subheadline)
                            Text(model.updateState.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.updateState.hasUpdate {
                            Button("下载更新") { model.openUpdatePage() }
                        }
                        Button(model.updateState.isChecking ? "检查中…" : "检查更新") {
                            model.checkForUpdates(force: true)
                        }.disabled(model.updateState.isChecking)
                    }.padding(6)
                }
            }
            .padding(20)
            .frame(width: 460, alignment: .topLeading)
        }
        .frame(width: 460, height: 680)
    }
}

@main
struct YurainApp: App {
    @NSApplicationDelegateAdaptor(AppModel.self) private var model
    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: model)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: model.guardActive ? "bolt.fill" : "bolt")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
