import Foundation
import ServiceManagement

/// Start-at-login, owned by the app itself.
///
/// Only the app can register itself with the system - an installer script
/// cannot do it on the app's behalf. So the installer merely leaves a request
/// flag in the defaults, and the app honours it on its next launch.
@MainActor
enum LoginItem {

    /// Written by the installer's optional "start at login" choice.
    static let requestedKey = "autostart.requested"

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            DebugLogger.shared.log(
                "login item \(enabled ? "register" : "unregister") failed: \(error.localizedDescription)",
                source: "App"
            )
            return false
        }
    }

    /// Consumes the installer's request: registers once and clears the flag, so
    /// turning autostart off later is never fought by a stale marker.
    static func honourInstallerRequest(defaults: UserDefaults = .standard) {
        guard defaults.bool(forKey: requestedKey) else { return }
        defaults.removeObject(forKey: requestedKey)
        if setEnabled(true) {
            DebugLogger.shared.log("login item enabled by installer request", source: "App")
        }
    }
}
