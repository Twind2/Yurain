import Foundation
import ServiceManagement

enum PowerHelperAccess: Equatable {
    case enabled
    case requiresApproval
    case notRegistered
    case unavailable

    var description: String {
        switch self {
        case .enabled: return "已授权"
        case .requiresApproval: return "等待系统批准"
        case .notRegistered: return "尚未授权"
        case .unavailable: return "辅助程序不可用"
        }
    }
}

// A LaunchDaemon may take a moment to start after the user approves it. XPC
// can leave a message queued while that happens, so every request needs a
// finite lifetime and must only complete once (reply and timeout can race).
private final class PowerHelperReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let completion: (Bool, Bool, String?) -> Void

    init(completion: @escaping (Bool, Bool, String?) -> Void) {
        self.completion = completion
    }

    @discardableResult
    func finish(active: Bool, owned: Bool, error: String?) -> Bool {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return false
        }
        completed = true
        lock.unlock()
        completion(active, owned, error)
        return true
    }
}

@MainActor
final class PowerHelperClient {
    // Recreate SMAppService for every status lookup. Login Item approval is
    // changed by System Settings in another process; retaining one service
    // object can otherwise leave the app showing the old status until restart.
    private var service: SMAppService {
        SMAppService.daemon(plistName: YurainPowerHelperConstants.plistName)
    }
    private var connection: NSXPCConnection?
    private var connectionGeneration = 0
    private let requestTimeout: TimeInterval = 15

    var access: PowerHelperAccess {
#if YURAIN_ADHOC_BUILD && !YURAIN_INSECURE_ADHOC_BUILD
        // Development binaries cannot authenticate an XPC peer and the helper
        // rejects every connection in this build configuration.
        return .unavailable
#else
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
#endif
    }

    func register() throws {
#if YURAIN_ADHOC_BUILD && !YURAIN_INSECURE_ADHOC_BUILD
        throw NSError(domain: "Yurain.PowerHelper", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "临时签名构建不支持电源辅助程序"])
#else
        try service.register()
#endif
    }

    func reregister() throws {
#if YURAIN_ADHOC_BUILD && !YURAIN_INSECURE_ADHOC_BUILD
        throw NSError(domain: "Yurain.PowerHelper", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "临时签名构建不支持电源辅助程序"])
#else
        let currentService = service
        if currentService.status == .enabled { try currentService.unregister() }
        try currentService.register()
#endif
    }

    func openApprovalSettings() {
#if !YURAIN_ADHOC_BUILD || YURAIN_INSECURE_ADHOC_BUILD
        SMAppService.openSystemSettingsLoginItems()
#endif
    }

    func disconnect() {
        connectionGeneration += 1
        connection?.invalidate()
        connection = nil
    }

    private func proxy(errorHandler: @escaping (Error) -> Void) -> YurainPowerHelperProtocol? {
        guard access == .enabled else { return nil }
        if connection == nil {
            let newConnection = NSXPCConnection(
                machServiceName: YurainPowerHelperConstants.machServiceName,
                options: .privileged)
            let generation = connectionGeneration + 1
            connectionGeneration = generation
            newConnection.remoteObjectInterface = NSXPCInterface(with: YurainPowerHelperProtocol.self)
            newConnection.invalidationHandler = { [weak self] in
                Task { @MainActor in
                    guard let self, self.connectionGeneration == generation else { return }
                    self.connection = nil
                }
            }
            newConnection.interruptionHandler = { [weak self] in
                Task { @MainActor in
                    guard let self, self.connectionGeneration == generation else { return }
                    self.connection = nil
                }
            }
            newConnection.resume()
            connection = newConnection
        }
        return connection?.remoteObjectProxyWithErrorHandler(errorHandler) as? YurainPowerHelperProtocol
    }

    private func timeout(_ gate: PowerHelperReplyGate) {
        DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeout) { [weak self] in
            guard gate.finish(active: false, owned: false, error: "电源辅助程序响应超时") else { return }
            // Force a new connection for the retry. This also prevents the
            // UI from remaining in “正在开启” when launchd never brought the
            // newly-approved daemon online.
            self?.disconnect()
        }
    }

    func setSleepDisabled(_ disabled: Bool,
                          completion: @escaping (Bool, Bool, String?) -> Void) {
        let gate = PowerHelperReplyGate(completion: completion)
        guard let proxy = proxy(errorHandler: { error in
            _ = gate.finish(active: false, owned: false, error: error.localizedDescription)
        }) else {
            _ = gate.finish(active: false, owned: false, error: "需要先授权 Yurain 电源辅助程序")
            return
        }
        proxy.setSleepDisabled(disabled) { active, owned, error in
            _ = gate.finish(active: active, owned: owned, error: error)
        }
        timeout(gate)
    }

    func getSleepDisabled(completion: @escaping (Bool, Bool, String?) -> Void) {
        let gate = PowerHelperReplyGate(completion: completion)
        let currentAccess = access
        guard let proxy = proxy(errorHandler: { error in
            _ = gate.finish(active: false, owned: false, error: error.localizedDescription)
        }) else {
            _ = gate.finish(active: false, owned: false,
                            error: currentAccess == .requiresApproval ? "等待系统批准" : "辅助程序尚未授权")
            return
        }
        proxy.getSleepDisabled { active, owned, error in
            _ = gate.finish(active: active, owned: owned, error: error)
        }
        timeout(gate)
    }

    func heartbeat() {
        proxy(errorHandler: { _ in })?.heartbeat { _ in }
    }
}
