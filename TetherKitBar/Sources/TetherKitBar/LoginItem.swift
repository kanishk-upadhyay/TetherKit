import Foundation
import ServiceManagement

@available(macOS 13.0, *)
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    static func toggle() -> Bool {
        do {
            if isEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            return isEnabled
        } catch {
            return isEnabled
        }
    }
}
