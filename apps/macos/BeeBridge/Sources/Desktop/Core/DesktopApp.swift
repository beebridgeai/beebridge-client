import AppKit
import CoreServices
import SwiftUI

@MainActor
final class DesktopDelegate: NSObject, NSApplicationDelegate {
    let store: DesktopStore

    private let currentLaunchEvent: () -> NSAppleEventDescriptor?
    private let stayInMenuBar: () -> Void
    private var openConnectionCenter: (() -> Void)?
    private var connectionCenterRequested = false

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
        let atLogin = launchedAtLogin()
        store.start()
        if atLogin { stayInMenuBar() }
        else { requestConnectionCenter() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        store.activated()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        requestConnectionCenter()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func setConnectionCenterAction(_ action: @escaping () -> Void) {
        openConnectionCenter = action
        openRequestedConnectionCenter()
    }

    private func requestConnectionCenter() {
        connectionCenterRequested = true
        openRequestedConnectionCenter()
    }

    private func openRequestedConnectionCenter() {
        guard connectionCenterRequested, let openConnectionCenter else { return }
        connectionCenterRequested = false
        openConnectionCenter()
    }

    private func launchedAtLogin() -> Bool {
        // A missing launch event cannot distinguish a login item from a directly opened executable.
        guard let event = currentLaunchEvent(), event.eventClass == AEEventClass(kCoreEventClass),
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

    var body: some Scene {
        // Keep the menu extra first so SwiftUI has no default window to open on macOS 14.
        MenuBarExtra {
            DesktopMenuView(store: delegate.store)
                .preferredColorScheme(.light)
                .onAppear { delegate.store.menuOpened() }
        } label: {
            DesktopMenuBarLabel(delegate: delegate)
        }
        .menuBarExtraStyle(.window)
        Settings {
            DesktopSettingsView(store: delegate.store)
                .preferredColorScheme(.light)
        }
        Window("蜂桥", id: "main") {
            DesktopWindowView(store: delegate.store)
                .frame(minWidth: 720, minHeight: 490)
                .preferredColorScheme(.light)
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1060, height: 720)
    }
}

@MainActor
private struct DesktopMenuBarLabel: View {
    let delegate: DesktopDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let image = DesktopMark.menuBarImage {
                Image(nsImage: image)
                    .renderingMode(.template)
                    .accessibilityLabel("蜂桥")
            } else {
                Text("蜂桥")
            }
        }
        .onAppear {
            let openWindow = openWindow
            delegate.setConnectionCenterAction {
                DispatchQueue.main.async {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate()
                    openWindow(id: "main")
                }
            }
        }
    }
}
