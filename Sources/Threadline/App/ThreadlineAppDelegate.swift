import AppKit
import ServiceManagement

/// Launch details SwiftUI does not expose: whether macOS opened Threadline by
/// itself at login, and explicit requests to open it again.
@MainActor
final class ThreadlineAppDelegate: NSObject, NSApplicationDelegate {
    let dockPresentation = DockPresentationController()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // macOS can also reopen apps that were running at logout. The login
        // item already covers that, and only it identifies itself as such.
        if SMAppService.mainApp.status == .enabled {
            NSApp.disableRelaunchOnLogin()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        dockPresentation.finishLaunching(isLoginLaunch: Self.isLoginLaunch)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        Task { await dockPresentation.openLibrary() }
        // SwiftUI does not reopen a window for a menu-bar-only app.
        return false
    }

    private static var isLoginLaunch: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return LaunchEvent.isLoginLaunch(event)
    }
}

enum LaunchEvent {
    static func isLoginLaunch(_ event: NSAppleEventDescriptor) -> Bool {
        event.eventClass == AEEventClass(kCoreEventClass)
            && event.eventID == AEEventID(kAEOpenApplication)
            && event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                == OSType(keyAELaunchedAsLogInItem)
    }
}
