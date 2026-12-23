import AppKit
import XCTest
@testable import Threadline

@MainActor
final class LaunchPresentationTests: XCTestCase {
    func testOnlyALoginLaunchWithAMenuBarItemStaysOutOfTheDock() {
        XCTAssertTrue(DockPresentationPolicy.startsInMenuBar(isLoginLaunch: true, showsMenuBarItem: true))
        XCTAssertFalse(DockPresentationPolicy.startsInMenuBar(isLoginLaunch: false, showsMenuBarItem: true))
        // Without the menu bar item the window is the only way in.
        XCTAssertFalse(DockPresentationPolicy.startsInMenuBar(isLoginLaunch: true, showsMenuBarItem: false))
    }

    func testLoginLaunchIsReadFromTheOpenEvent() {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        XCTAssertFalse(LaunchEvent.isLoginLaunch(event))
        event.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        XCTAssertTrue(LaunchEvent.isLoginLaunch(event))
    }

    func testWindowCreatedBeforeTheLoginEventIsNeverShown() throws {
        let suite = "threadline-launch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = DockPresentationController(defaults: defaults)
        let window = CloseRecordingWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false

        controller.libraryWindowWillAppear(window)
        controller.registerLibraryWindow(window)
        XCTAssertEqual(window.alphaValue, 0)
        XCTAssertEqual(window.closeCount, 0, "The window is held until the launch event is known")

        controller.finishLaunching(isLoginLaunch: true)
        XCTAssertEqual(window.closeCount, 1)
        XCTAssertEqual(window.alphaValue, 0)
    }
}

private final class CloseRecordingWindow: NSWindow {
    private(set) var closeCount = 0
    override func close() { closeCount += 1 }
}
