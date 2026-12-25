import AppKit
import CoreServices
import SwiftUI

@MainActor
final class DesktopDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let store: DesktopStore
    @Published private(set) var pendingConnectionCenterRequest: UUID?

    private let currentLaunchEvent: () -> NSAppleEventDescriptor?
    private let stayInMenuBar: () -> Void
    private var claudeObservers: [NSObjectProtocol] = []

    override convenience init() {
        self.init(store: DesktopStore(), currentLaunchEvent: { NSAppleEventManager.shared().currentAppleEvent },
                  stayInMenuBar: { NSApp.setActivationPolicy(.accessory) })
    }

    init(store: DesktopStore, currentLaunchEvent: @escaping () -> NSAppleEventDescriptor?,
         stayInMenuBar: @escaping () -> Void) {
        self.store = store
        self.currentLaunchEvent = currentLaunchEvent
        self.stayInMenuBar = stayInMenuBar
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Analytics.start()
        let launchEvent = currentLaunchEvent()
        store.start()
        let center = NSWorkspace.shared.notificationCenter
        claudeObservers = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { event in
            center.addObserver(forName: event, object: nil, queue: .main) { [weak self] event in
                guard let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.anthropic.claudefordesktop" else { return }
                Task { @MainActor [weak self] in self?.store.claudeDesktopProcessChanged() }
            }
        }
        if launchedAtLogin(launchEvent) { stayInMenuBar() }
        else if launchEvent?.eventID != AEEventID(kAEGetURL) { requestConnectionCenter() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        for observer in claudeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        claudeObservers = []
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        store.activated()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.count == 1, urls.first?.absoluteString == "beebridge://open" else { return }
        requestConnectionCenter()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        requestConnectionCenter()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func requestConnectionCenter() {
        if pendingConnectionCenterRequest == nil {
            pendingConnectionCenterRequest = UUID()
        }
    }

    func openRequestedConnectionCenter(_ open: () -> Void) {
        guard pendingConnectionCenterRequest != nil else { return }
        pendingConnectionCenterRequest = nil
        open()
    }

    private func launchedAtLogin(_ event: NSAppleEventDescriptor?) -> Bool {
        // A missing launch event cannot distinguish a login item from a directly opened executable.
        guard let event, event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        let marker = AEKeyword(keyAELaunchedAsLogInItem)
        if event.attributeDescriptor(forKeyword: marker) != nil || event.paramDescriptor(forKeyword: marker) != nil {
            return true
        }
        let properties = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))
        return properties?.enumCodeValue == marker || properties?.forKeyword(marker) != nil
    }
}

@main
struct BeeBridgeApplication: App {
    @NSApplicationDelegateAdaptor(DesktopDelegate.self) private var delegate
    @State private var menuInserted = true

    var body: some Scene {
        // Keep the menu extra first so SwiftUI has no default window to open on macOS 14.
        MenuBarExtra(isInserted: $menuInserted) {
            DesktopMenuView(store: delegate.store)
                .preferredColorScheme(.light)
                .onAppear { delegate.store.menuOpened() }
        } label: {
            if let image = DesktopMark.menuBarImage {
                Image(nsImage: image)
                    .renderingMode(.template)
                    .accessibilityLabel("蜂桥")
            } else {
                Text("蜂桥")
            }
        }
        .menuBarExtraStyle(.window)
        Settings {
            DesktopSettingsView(store: delegate.store)
                .preferredColorScheme(.light)
        }
        ConnectionCenterScene(delegate: delegate)
    }
}

private struct ConnectionCenterScene: Scene {
    @ObservedObject var delegate: DesktopDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("蜂桥", id: "main") {
            DesktopWindowView(store: delegate.store)
                .frame(minWidth: 720, minHeight: 490)
                .preferredColorScheme(.light)
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1060, height: 720)
        .onChange(of: delegate.pendingConnectionCenterRequest, initial: true) {
            delegate.openRequestedConnectionCenter {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate()
                openWindow(id: "main")
                if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" && $0.isMiniaturized }) {
                    window.deminiaturize(nil)
                }
            }
        }
    }
}
