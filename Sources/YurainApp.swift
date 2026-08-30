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

@MainActor
final class AppModel: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    @Published var ports: [PortSnapshot] = []
    @Published var guardActive = false
    @Published var manualGlobalGuard = false
    @Published var automaticGuardActive = false
    @Published var manualPreventLidSleep = false
    @Published var automaticPreventLidSleep = false
    @Published private(set) var onAC = true
    private var batteryPercentage: Int?
    @Published var launchAtLogin = false
    @Published var notificationStatus = "检查中…"
    @Published var guardPauseReason: String?
    @Published var lastActionError: String?

    private let defaults = UserDefaults.standard
    private let sleepGuard = PPKSleepGuard()
    private var timer: Timer?
    private var usbObserver: PPKUSBObserver?
    private let scanQueue = DispatchQueue(label: "app.yurain.hardware-scan", qos: .utility)
    private var refreshInFlight = false
    private var refreshPending = false
    private var menuVisible = false
    private var statusRightClickMonitor: Any?
    private var lastIdentities: Set<String>?
    private var lastDeviceNames: [String: String] = [:]
    private var lastConnectedDeviceInstances: Set<String>?
    private var settingsWindow: NSWindow?
    private var guardedIdentities: Set<String> {
        get { Set(defaults.stringArray(forKey: "guardedDeviceIdentities") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "guardedDeviceIdentities") }
    }
    private var lidGuardedIdentities: Set<String> {
        get { Set(defaults.stringArray(forKey: "lidGuardedDeviceIdentities") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "lidGuardedDeviceIdentities") }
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
    var preventLidSleep: Bool {
        get { manualPreventLidSleep || automaticPreventLidSleep }
        set {
            manualPreventLidSleep = newValue
            if !newValue { automaticPreventLidSleep = false }
            defaults.set(manualPreventLidSleep, forKey: "preventLidSleep")
            applyGuardPolicy()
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
        manualPreventLidSleep = defaults.bool(forKey: "preventLidSleep")
        let notifications = UNUserNotificationCenter.current()
        notifications.delegate = self
        notifications.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { NSLog("通知授权失败：%@", error.localizedDescription) }
            else if !granted { NSLog("通知已被用户关闭") }
            Task { @MainActor in self.updateNotificationStatus() }
        }
        refresh()
        restartTimer()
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

    func applicationWillTerminate(_ notification: Notification) {
        if let statusRightClickMonitor { NSEvent.removeMonitor(statusRightClickMonitor) }
        try? sleepGuard.setActive(false, preventSystemSleep: false)
    }

    private func showStatusContextMenu(for event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "关闭屏幕", action: #selector(contextDisplaySleep), keyEquivalent: "")
        menu.addItem(withTitle: globalGuardRequested ? "关闭保活" : "开启保活",
                     action: #selector(contextToggleGuard), keyEquivalent: "")
        menu.addItem(withTitle: preventLidSleep ? "关闭合盖不休眠" : "开启合盖不休眠",
                     action: #selector(contextTogglePreventLidSleep), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Yurain", action: #selector(contextQuit), keyEquivalent: "")
        for item in menu.items { item.target = self }
        if let view = event.window?.contentView { NSMenu.popUpContextMenu(menu, with: event, for: view) }
    }

    @objc private func contextDisplaySleep() { displaySleep() }
    @objc private func contextToggleGuard() { toggleGlobalGuard() }
    @objc private func contextTogglePreventLidSleep() { preventLidSleep.toggle() }
    @objc private func contextQuit() { NSApp.terminate(nil) }

    private func restartTimer() {
        timer?.invalidate()
        // USB notifications handle insertion/removal. Poll slowly in the
        // background and only use live telemetry cadence while the panel is open.
        let nextTimer = Timer(timeInterval: menuVisible ? 0.5 : 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // MenuBarExtra enters event-tracking modes while its popover is open.
        // A default-mode timer pauses there, which made hot-plug look stale.
        RunLoop.main.add(nextTimer, forMode: .common)
        timer = nextTimer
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
        let sleepProtectionRequested = globalGuardRequested || preventLidSleep
        if sleepProtectionRequested && !allowed {
            guardPauseReason = !onAC && acOnly ? "当前使用电池" : "电量不高于 20%"
        } else {
            guardPauseReason = nil
        }
        do {
            try sleepGuard.setActive(sleepProtectionRequested && allowed, preventSystemSleep: preventLidSleep)
            if lastActionError?.hasPrefix("保活启动失败") == true { lastActionError = nil }
        } catch {
            guardPauseReason = "启动失败"
            lastActionError = "保活启动失败：\(error.localizedDescription)"
        }
        guardActive = sleepGuard.isActive
        if sleepProtectionRequested && allowed && !guardActive && guardPauseReason == nil {
            guardPauseReason = "系统断言未生效"
        }
    }

    private func applyRefresh(devices scannedDevices: [[AnyHashable: Any]],
                              portRows rawPortRows: [[AnyHashable: Any]],
                              power: [AnyHashable: Any]) {
        refreshInFlight = false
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
        let connectedInstances = Set(ports.filter { $0.connected && !$0.devicePersistentIdentity.isEmpty }
            .map { "\($0.id)|\($0.devicePersistentIdentity)" })
        let liveGuarded = ports.filter { $0.connected && savedGuards.contains($0.devicePersistentIdentity) }
        let liveLidGuarded = ports.filter { $0.connected && savedLidGuards.contains($0.devicePersistentIdentity) }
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
        let fixedSize = NSSize(width: 460, height: 450)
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
        if saved.contains(identity) { saved.remove(identity) } else { saved.insert(identity) }
        lidGuardedIdentities = saved
        refresh()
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

}

struct PortCard: View {
    let port: PortSnapshot
    @ObservedObject var model: AppModel
    let showCable: () -> Void
    var displayTitle: String {
        if port.kind == "magsafe" { return port.deviceName.isEmpty ? "MagSafe" : "MagSafe - \(port.deviceName)" }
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
                                    Label("保活", systemImage: port.guarded ? "checkmark.circle.fill" : "circle")
                                        .font(.caption2).foregroundStyle(port.guarded ? .green : .secondary)
                                }
                                .buttonStyle(.plain)
                                .help(port.guarded ? "点击关闭此设备保活" : "点击开启此设备保活")
                                Button { model.toggleLidGuard(for: port.devicePersistentIdentity) } label: {
                                    Label("合盖", systemImage: port.lidGuarded ? "checkmark.circle.fill" : "circle")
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
                if port.configuredVoltage > 0 {
                    Text(String(format: "协商上限 %.0f V / %.2f A", port.configuredVoltage, port.configuredCurrent))
                        .font(.caption2).foregroundStyle(.secondary)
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
                let speed = port.speedText.isEmpty ? "未公开" : port.speedText
                Text("速率：\(speed) · 协议：\(port.protocols.isEmpty ? "未公开" : port.protocols) · 插头：\(port.orientation)")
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

    var body: some View {
        Group {
            if let selectedCablePortID,
               let port = model.ports.first(where: { $0.id == selectedCablePortID }) {
                CableDetailView(port: port) { self.selectedCablePortID = nil }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("端口状态").font(.title3).fontWeight(.semibold)
                    Spacer()
                    Button { model.preventLidSleep.toggle() } label: {
                        Label("合盖不休眠", systemImage: model.preventLidSleep ? "laptopcomputer.and.arrow.down" : "laptopcomputer")
                            .font(.caption)
                            .foregroundStyle(model.preventLidSleep ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help(model.preventLidSleep ? "已开启；点击后允许合盖休眠" : "已关闭；点击开启合盖不休眠")
                    Button { model.toggleGlobalGuard() } label: {
                        Label(model.guardStatusText,
                              systemImage: model.guardActive ? "moon.zzz.fill" :
                                (model.guardStatusPaused ? "pause.circle.fill" :
                                    (model.guardStatusStarting ? "hourglass" : "moon.zzz")))
                            .font(.caption)
                            .foregroundStyle(model.guardActive ? .green :
                                (model.guardStatusPaused ? .orange :
                                    (model.guardStatusStarting ? .blue : .secondary)))
                    }
                    .buttonStyle(.plain)
                    .help("只控制当前全局保活，不修改设备的自动保活设置")
                }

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
                HStack { Button("立即熄灭屏幕") { model.displaySleep() }; Button("设置…") { model.showSettings() }; Spacer(); Button("退出") { NSApp.terminate(nil) } }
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
    private func boolBinding(_ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void) -> Binding<Bool> { Binding(get: get, set: set) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("保活") {
                VStack(alignment: .leading, spacing: 10) {
                Toggle("仅接电源时保活", isOn: boolBinding({ model.acOnly }, { model.acOnly = $0 }))
                Toggle("电量 ≤ 20% 时停止", isOn: boolBinding({ model.batteryFloor }, { model.batteryFloor = $0 }))
                Toggle("合盖不休眠", isOn: boolBinding({ model.preventLidSleep }, { model.preventLidSleep = $0 }))
                Text("默认关闭，可手动开启，也可由设备插入偏好触发；部分 Mac 仍会受系统合盖策略限制。").font(.caption).foregroundStyle(.secondary)
                Text("设备旁的“保活”只记录该设备插入时是否自动开启。顶部“全局保活”只控制当前状态，开关它不会修改任何设备记录。").font(.caption).foregroundStyle(.secondary)
                }.padding(6)
            }
            GroupBox("应用") {
                VStack(alignment: .leading, spacing: 10) {
                Toggle("开机自动启动", isOn: Binding(get: { model.launchAtLogin }, set: { _ in model.toggleLaunchAtLogin() }))
                HStack {
                    Text("插拔通知：\(model.notificationStatus)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("测试") { model.sendTestNotification() }
                    if model.notificationStatus != "已开启" { Button("系统设置…") { model.openNotificationSettings() } }
                }
                }.padding(6)
            }
            Spacer(minLength: 0)
        }.padding(20).frame(width: 460, height: 450, alignment: .topLeading)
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
