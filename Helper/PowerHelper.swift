import Foundation
import Security

private enum PowerHelperError: LocalizedError {
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let message): return message.isEmpty ? "pmset 执行失败" : message
        }
    }
}

private final class SleepPolicyManager {
    static let shared = SleepPolicyManager()

    private let queue = DispatchQueue(label: "com.twind.Yurain.PowerHelper.policy")
    private let ownershipURL = URL(fileURLWithPath: "/var/db/com.twind.Yurain.PowerHelper.owned")
    private var ownsSleepDisabled = false
    private var lastHeartbeat = Date()
    private var watchdog: DispatchSourceTimer?

    private init() {
        // A marker left behind means the app or helper stopped unexpectedly.
        // Restore safe system behavior before accepting a new client.
        if FileManager.default.fileExists(atPath: ownershipURL.path) {
            do {
                try runPMSet(["-a", "disablesleep", "0"])
                try? FileManager.default.removeItem(at: ownershipURL)
            } catch {
                ownsSleepDisabled = true
                lastHeartbeat = .distantPast
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in self?.checkWatchdog() }
        timer.resume()
        watchdog = timer
    }

    func setDisabled(_ disabled: Bool, reply: @escaping (Bool, Bool, String?) -> Void) {
        queue.async {
            do {
                let wasDisabled = try self.readDisabled()
                if disabled {
                    if !wasDisabled {
                        // Create the recovery marker before changing the system
                        // setting. A crash in the narrow enable window will then
                        // still be repaired the next time the helper starts.
                        guard FileManager.default.createFile(atPath: self.ownershipURL.path, contents: Data()) else {
                            throw PowerHelperError.commandFailed("无法记录安全恢复状态")
                        }
                        self.ownsSleepDisabled = true
                        do {
                            try self.runPMSet(["-a", "disablesleep", "1"])
                            guard try self.readDisabled() else {
                                throw PowerHelperError.commandFailed("系统未应用 SleepDisabled")
                            }
                        } catch {
                            // If restoration also fails, keep ownership and the
                            // marker so the watchdog can retry instead of
                            // forgetting that SleepDisabled may still be on.
                            _ = self.restoreSleepIfOwned()
                            throw error
                        }
                    }
                    self.lastHeartbeat = Date()
                } else if self.ownsSleepDisabled {
                    try self.runPMSet(["-a", "disablesleep", "0"])
                    self.ownsSleepDisabled = false
                    try? FileManager.default.removeItem(at: self.ownershipURL)
                }
                let actual = try self.readDisabled()
                reply(actual, self.ownsSleepDisabled, nil)
            } catch {
                reply((try? self.readDisabled()) ?? false, self.ownsSleepDisabled, error.localizedDescription)
            }
        }
    }

    func getDisabled(reply: @escaping (Bool, Bool, String?) -> Void) {
        queue.async {
            do { reply(try self.readDisabled(), self.ownsSleepDisabled, nil) }
            catch { reply(false, self.ownsSleepDisabled, error.localizedDescription) }
        }
    }

    func heartbeat(reply: @escaping (Bool) -> Void) {
        queue.async {
            self.lastHeartbeat = Date()
            reply(true)
        }
    }

    func clientDisconnected() {
        queue.async {
            guard self.ownsSleepDisabled else { return }
            _ = self.restoreSleepIfOwned()
        }
    }

    private func checkWatchdog() {
        guard ownsSleepDisabled, Date().timeIntervalSince(lastHeartbeat) > 90 else { return }
        _ = restoreSleepIfOwned()
    }

    @discardableResult
    private func restoreSleepIfOwned() -> Bool {
        guard ownsSleepDisabled else { return false }
        do {
            try runPMSet(["-a", "disablesleep", "0"])
            ownsSleepDisabled = false
            try? FileManager.default.removeItem(at: ownershipURL)
            return true
        } catch {
            // Keep both the ownership state and marker. The watchdog will try
            // again, and a future helper launch can perform the same recovery.
            lastHeartbeat = .distantPast
            NSLog("恢复 SleepDisabled 失败：%@", error.localizedDescription)
            return false
        }
    }

    private func readDisabled() throws -> Bool {
        let output = try runProcess(arguments: ["-g", "live"])
        return output.range(of: #"SleepDisabled\s+1"#, options: .regularExpression) != nil
    }

    private func runPMSet(_ arguments: [String]) throws { _ = try runProcess(arguments: arguments) }

    private func runProcess(arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else { throw PowerHelperError.commandFailed(message) }
        return message
    }
}

private final class PowerHelperService: NSObject, YurainPowerHelperProtocol {
    func setSleepDisabled(_ disabled: Bool, withReply reply: @escaping (Bool, Bool, String?) -> Void) {
        SleepPolicyManager.shared.setDisabled(disabled, reply: reply)
    }
    func getSleepDisabled(withReply reply: @escaping (Bool, Bool, String?) -> Void) {
        SleepPolicyManager.shared.getDisabled(reply: reply)
    }
    func heartbeat(withReply reply: @escaping (Bool) -> Void) {
        SleepPolicyManager.shared.heartbeat(reply: reply)
    }
}

private final class PowerHelperDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
#if YURAIN_ADHOC_BUILD
        // An ad-hoc binary has no trustworthy caller identity. Never expose
        // this root service from a development build.
        return false
#else
        connection.exportedInterface = NSXPCInterface(with: YurainPowerHelperProtocol.self)
        connection.exportedObject = PowerHelperService()
        connection.invalidationHandler = { SleepPolicyManager.shared.clientDisconnected() }
        connection.resume()
        return true
#endif
    }
}

private func ownTeamIdentifier() -> String? {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
    var information: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
          let values = information as? [CFString: Any] else { return nil }
    return values[kSecCodeInfoTeamIdentifier] as? String
}

@main
struct YurainPowerHelperMain {
    static func main() {
        let listener = NSXPCListener(machServiceName: YurainPowerHelperConstants.machServiceName)
#if !YURAIN_ADHOC_BUILD && !YURAIN_INSECURE_ADHOC_BUILD
        guard let team = ownTeamIdentifier() else { fatalError("Missing Team ID in helper signature") }
        listener.setConnectionCodeSigningRequirement(
            "identifier \"\(YurainPowerHelperConstants.appBundleIdentifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"")
#endif
        let delegate = PowerHelperDelegate()
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime((listener, delegate)) { RunLoop.main.run() }
    }
}
