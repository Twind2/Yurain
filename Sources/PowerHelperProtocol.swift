import Foundation

enum YurainPowerHelperConstants {
    static let machServiceName = "com.twind.Yurain.PowerHelper"
    static let plistName = "com.twind.Yurain.PowerHelper.plist"
    static let appBundleIdentifier = "com.twind.Yurain"
}

@objc protocol YurainPowerHelperProtocol {
    func setSleepDisabled(_ disabled: Bool,
                          withReply reply: @escaping (Bool, Bool, String?) -> Void)
    func getSleepDisabled(withReply reply: @escaping (Bool, Bool, String?) -> Void)
    func heartbeat(withReply reply: @escaping (Bool) -> Void)
}
