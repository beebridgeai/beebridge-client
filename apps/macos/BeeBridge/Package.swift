// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "BeeBridgeDesktop",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "BeeBridge", targets: ["BeeBridgeDesktop"]),
               .executable(name: "BeeBridgeCredential", targets: ["BeeBridgeCredential"])],
    dependencies: [.package(url: "https://github.com/dduan/TOMLDecoder.git", revision: "a2bbd2796fe3064e107de18cb56031052c4fa899"),
                   .package(url: "https://github.com/PostHog/posthog-ios.git", from: "4.0.0")],
    targets: [
        .executableTarget(name: "BeeBridgeDesktop", dependencies: ["CredentialVault", .product(name: "TOMLDecoder", package: "TOMLDecoder"), .product(name: "PostHog", package: "posthog-ios")], path: "Sources/Desktop", resources: [.copy("UI/Assets")]),
        .executableTarget(name: "BeeBridgeCredential", dependencies: ["CredentialVault"], path: "Sources/Credential"),
        .target(name: "CredentialVault", path: "Sources/CredentialVault"),
        .testTarget(name: "DesktopTests", dependencies: ["BeeBridgeDesktop"], path: "Tests/DesktopTests")
    ]
)
