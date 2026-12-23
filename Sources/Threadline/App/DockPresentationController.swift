import AppKit
import Observation
import SwiftUI

enum DockPresentationPolicy {
    static func activationPolicy(
        hasLibraryWindow: Bool,
        isPreparingToOpenLibrary: Bool,
        showsMenuBarItem: Bool
    ) -> NSApplication.ActivationPolicy {
        if !showsMenuBarItem || hasLibraryWindow || isPreparingToOpenLibrary {
            return .regular
        }
        return .accessory
    }

    /// A login launch stays in the menu bar. Without that item the library
    /// window is the only way to reach the app, so it still opens.
    static func startsInMenuBar(isLoginLaunch: Bool, showsMenuBarItem: Bool) -> Bool {
        isLoginLaunch && showsMenuBarItem
    }
}

@MainActor
@Observable
final class DockPresentationController {
    private final class WeakWindow {
        weak var value: NSWindow?

        init(_ value: NSWindow) {
            self.value = value
        }
    }

    private var libraryWindows: [ObjectIdentifier: WeakWindow] = [:]
    private var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var isPreparingToOpenLibrary = false
    private var openRequestGeneration = 0
    private var showsMenuBarItem: Bool
    /// Becoming a regular app even briefly leaves an icon in the Dock's recent
    /// applications, so a login launch must never show the library window.
    /// SwiftUI creates that window before macOS says how the app was opened;
    /// until then it is held invisible.
    private enum LaunchState {
        case undecided
        case menuBarOnly
        case open
    }

    private var launchState = LaunchState.undecided
    /// SwiftUI only opens windows through a view's environment, so a mounted
    /// view provides the action for requests that arrive through AppKit.
    @ObservationIgnored var presentLibraryWindow: (() -> Void)?
    private var heldWindow: WeakWindow?

    init(defaults: UserDefaults = .standard) {
        if defaults.object(forKey: "showMenuBarItem") == nil {
            showsMenuBarItem = true
        } else {
            showsMenuBarItem = defaults.bool(forKey: "showMenuBarItem")
        }
    }

    /// Called once macOS has delivered the launch event.
    func finishLaunching(isLoginLaunch: Bool) {
        guard launchState == .undecided else { return }
        let window = heldWindow?.value
        heldWindow = nil
        if DockPresentationPolicy.startsInMenuBar(
            isLoginLaunch: isLoginLaunch,
            showsMenuBarItem: showsMenuBarItem
        ) {
            launchState = .menuBarOnly
            window?.close()
        } else {
            launchState = .open
            if let window { registerLibraryWindow(window) }
        }
    }

    /// Called before SwiftUI puts the window on screen.
    func libraryWindowWillAppear(_ window: NSWindow) {
        guard launchState != .open else { return }
        window.alphaValue = 0
        window.animationBehavior = .none
    }

    func registerLibraryWindow(_ window: NSWindow) {
        switch launchState {
        case .undecided:
            heldWindow = WeakWindow(window)
            return
        case .menuBarOnly:
            window.close()
            return
        case .open:
            if window.alphaValue == 0 {
                window.alphaValue = 1
                window.animationBehavior = .default
            }
        }
        let identifier = ObjectIdentifier(window)
        let shouldFocusForExplicitOpen = isPreparingToOpenLibrary
        if libraryWindows[identifier]?.value == nil {
            libraryWindows[identifier] = WeakWindow(window)
        }
        if closeObservers[identifier] == nil {
            closeObservers[identifier] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.libraryWindowDidClose(identifier)
                }
            }
        }

        isPreparingToOpenLibrary = false
        reconcileActivationPolicy()
        if shouldFocusForExplicitOpen {
            focus(window)
        }
    }

    func setMenuBarItemVisible(_ isVisible: Bool) {
        guard showsMenuBarItem != isVisible else { return }
        showsMenuBarItem = isVisible
        reconcileActivationPolicy()
    }

    /// The single path for every explicit request to see the library: the
    /// menu bar panel, Finder, Spotlight, and the Dock.
    func openLibrary() async {
        launchState = .open
        if focusLibraryWindowIfAvailable() { return }
        await prepareToOpenLibrary()
        presentLibraryWindow?()
        await Task.yield()
        focusLibraryWindowIfAvailable()
    }

    private func prepareToOpenLibrary() async {
        openRequestGeneration += 1
        let generation = openRequestGeneration
        isPreparingToOpenLibrary = true
        reconcileActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
        await Task.yield()

        // If SwiftUI cannot satisfy the open request, do not pin the Dock
        // forever. A successfully attached bridge clears this state earlier.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self,
                  self.openRequestGeneration == generation,
                  self.liveLibraryWindows.isEmpty else { return }
            self.isPreparingToOpenLibrary = false
            self.reconcileActivationPolicy()
        }
    }

    @discardableResult
    func focusLibraryWindowIfAvailable() -> Bool {
        guard let window = liveLibraryWindows.first else { return false }
        isPreparingToOpenLibrary = false
        reconcileActivationPolicy()
        focus(window)
        return true
    }

    private var liveLibraryWindows: [NSWindow] {
        var windows: [NSWindow] = []
        var staleIdentifiers: [ObjectIdentifier] = []
        for (identifier, weakWindow) in libraryWindows {
            if let window = weakWindow.value {
                windows.append(window)
            } else {
                staleIdentifiers.append(identifier)
            }
        }
        for identifier in staleIdentifiers {
            removeTracking(for: identifier)
        }
        return windows
    }

    private func libraryWindowDidClose(_ identifier: ObjectIdentifier) {
        removeTracking(for: identifier)
        reconcileActivationPolicy()
    }

    private func removeTracking(for identifier: ObjectIdentifier) {
        libraryWindows.removeValue(forKey: identifier)
        if let observer = closeObservers.removeValue(forKey: identifier) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func reconcileActivationPolicy() {
        let desired = DockPresentationPolicy.activationPolicy(
            hasLibraryWindow: !liveLibraryWindows.isEmpty,
            isPreparingToOpenLibrary: isPreparingToOpenLibrary,
            showsMenuBarItem: showsMenuBarItem
        )
        guard NSApp.activationPolicy() != desired else { return }
        NSApp.setActivationPolicy(desired)
    }

    private func focus(_ window: NSWindow) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Embedded only in the `library` scene, so Settings and menu-bar windows can
/// never be mistaken for the main library window.
struct LibraryWindowRegistrationView: NSViewRepresentable {
    let controller: DockPresentationController

    func makeNSView(context: Context) -> NSView {
        let view = WindowObservingView(frame: .zero)
        view.willEnterWindow = { [weak controller] in controller?.libraryWindowWillAppear($0) }
        registerWindow(of: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        registerWindow(of: nsView)
    }

    private func registerWindow(of view: NSView) {
        DispatchQueue.main.async { [weak view, weak controller] in
            guard let window = view?.window else { return }
            controller?.registerLibraryWindow(window)
        }
    }
}

private final class WindowObservingView: NSView {
    var willEnterWindow: ((NSWindow) -> Void)?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let newWindow { willEnterWindow?(newWindow) }
    }
}

struct DockMenuBarPreferenceObserver: View {
    let controller: DockPresentationController
    @AppStorage("showMenuBarItem") private var showMenuBarItem = true

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .task {
                controller.setMenuBarItemVisible(showMenuBarItem)
            }
            .onChange(of: showMenuBarItem) { _, isVisible in
                controller.setMenuBarItemVisible(isVisible)
            }
            .accessibilityHidden(true)
    }
}
