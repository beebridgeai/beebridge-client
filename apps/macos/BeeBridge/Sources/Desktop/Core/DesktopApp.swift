import SwiftUI
import AppKit

private final class DesktopDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct BeeBridgeApplication: App {
    @NSApplicationDelegateAdaptor(DesktopDelegate.self) private var delegate
    @StateObject private var store = DesktopStore()

    var body: some Scene {
        Window("蜂桥", id: "main") {
            DesktopWindowView(store: store)
                .frame(minWidth: 720, minHeight: 490)
                .preferredColorScheme(.light)
                .task { store.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    store.activated()
                }
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1060, height: 720)
        Settings {
            DesktopClaudeGatewaySettings(store: store)
                .preferredColorScheme(.light)
        }
        MenuBarExtra {
            DesktopMenuView(store: store)
                .preferredColorScheme(.light)
                .onAppear { store.menuOpened() }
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
    }
}
