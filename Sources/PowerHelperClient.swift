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

@MainActor
final class PowerHelperClient {
    private let service = SMAppService.daemon(plistName: YurainPowerHelperConstants.plistName)
    private var connection: NSXPCConnection?

    var access: PowerHelperAccess {
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    func register() throws { try service.register() }

    func openApprovalSettings() { SMAppService.openSystemSettingsLoginItems() }

    func disconnect() {
        connection?.invalidate()
        connection = nil
    }

    private func proxy(errorHandler: @escaping (Error) -> Void) -> YurainPowerHelperProtocol? {
        guard access == .enabled else { return nil }
        if connection == nil {
            let newConnection = NSXPCConnection(
                machServiceName: YurainPowerHelperConstants.machServiceName,
                options: .privileged)
            newConnection.remoteObjectInterface = NSXPCInterface(with: YurainPowerHelperProtocol.self)
            newConnection.invalidationHandler = { [weak self] in
                Task { @MainActor in self?.connection = nil }
            }
            newConnection.interruptionHandler = { [weak self] in
                Task { @MainActor in self?.connection = nil }
            }
            newConnection.resume()
            connection = newConnection
        }
        return connection?.remoteObjectProxyWithErrorHandler(errorHandler) as? YurainPowerHelperProtocol
    }

    func setSleepDisabled(_ disabled: Bool,
                          completion: @escaping (Bool, Bool, String?) -> Void) {
        guard let proxy = proxy(errorHandler: { completion(false, false, $0.localizedDescription) }) else {
            completion(false, false, "需要先授权 Yurain 电源辅助程序")
            return
        }
        proxy.setSleepDisabled(disabled, withReply: completion)
    }

    func getSleepDisabled(completion: @escaping (Bool, Bool, String?) -> Void) {
        guard let proxy = proxy(errorHandler: { completion(false, false, $0.localizedDescription) }) else {
            completion(false, false, access == .requiresApproval ? "等待系统批准" : "辅助程序尚未授权")
            return
        }
        proxy.getSleepDisabled(withReply: completion)
    }

    func heartbeat() {
        proxy(errorHandler: { _ in })?.heartbeat { _ in }
    }
}
