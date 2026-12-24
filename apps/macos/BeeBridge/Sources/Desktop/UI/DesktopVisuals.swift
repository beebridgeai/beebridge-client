import AppKit
import SwiftUI

enum DesktopPalette {
    static let canvas = Color(desktopHex: 0xFBFBF8)
    // Opaque sRGB equivalents of the rail gradient over the paper background.
    static let sidebar = LinearGradient(
        stops: [
            .init(color: contrastColor(0xEDEFE7, increased: 0xF6F7F1), location: 0.04),
            .init(color: contrastColor(0xF2F1EA, increased: 0xF6F7F1), location: 0.49),
            .init(color: contrastColor(0xEDEEE8, increased: 0xF6F7F1), location: 1),
        ], startPoint: .topLeading, endPoint: .bottomTrailing
    )
    static let surface = Color(desktopHex: 0xFFFFFF)
    static let panel = contrastColor(0xFDFEF8, increased: 0xF6F7F1)
    static let mutedSurface = Color(desktopHex: 0xF0F1EB)
    static let tableHeader = Color(desktopHex: 0xF4F5EF)
    static let border = contrastColor(0xE2E3DC, increased: 0x858B7E)
    static let sidebarBorder = contrastColor(0xDCDED5, increased: 0x858B7E)
    static let ink = Color(desktopHex: 0x282A26)
    static let mutedInk = contrastColor(0x656961, increased: 0x41483C)
    static let sidebarInk = Color(desktopHex: 0x52564F)
    static let sidebarSelectionInk = Color(desktopHex: 0x503A11)
    static let sidebarSelectionBorder = contrastColor(0xE9D598, increased: 0x8A652B)
    static let goldSoft = Color(desktopHex: 0xF5E3AD)
    static let accentInk = Color(desktopHex: 0x6E4D12)

    static let sourceBorder = contrastColor(0xDCE0D6, increased: 0x69715F)
    static let sourceInactiveInk = contrastColor(0x62665F, increased: 0x41483C)
    static let sourceOfficialInk = Color(desktopHex: 0x22271F)
    static let sourceBee = Color(desktopHex: 0xF7D17F)
    static let sourceBeeBorder = contrastColor(0xEAC171, increased: 0x8A652B)
    static let sourceBeeInk = Color(desktopHex: 0x52390D)

    static let walletInk = Color(desktopHex: 0xFCF9EC)
    static let walletBorder = Color(desktopHex: 0x2B3029)
    static let walletLabel = Color(desktopHex: 0xE4E6D7)
    static let walletIcon = Color(desktopHex: 0xE5CB88)
    static let walletCurrency = Color(desktopHex: 0xD3CDA9)
    static let walletCaption = Color(desktopHex: 0xD0D3C5)
    static let panelWallet = Color(desktopHex: 0x30382C)
    static let panelWalletInk = Color(desktopHex: 0xF8F7E9)

    static let goldBar = Color(desktopHex: 0xD8B974)
    static let goldBarSelected = Color(desktopHex: 0x9C7330)
    static let overviewBar = LinearGradient(colors: [goldBar, Color(desktopHex: 0xEAD7A7)],
                                            startPoint: .top, endPoint: .bottom)
    static let chartRule = contrastColor(0xE4E6DD, increased: 0x858B7E)
    static let chartInk = Color(desktopHex: 0x66643F)
    static let heatLevels = [0xEFF0F4, 0xD6D3F1, 0xAAA5E9, 0x7C72DD, 0x5144C9].map(Color.init(desktopHex:))
    static let heatUnknown = Color(desktopHex: 0xF9F9FB)
    static let heatHatch = contrastColor(0xD9DBE6, increased: 0x85889D)
    static let heatInk = contrastColor(0x666874, increased: 0x414453)
    static let heatOutline = Color(desktopHex: 0x302763)

    fileprivate static func contrastColor(_ standard: UInt32, increased: UInt32) -> Color {
        Color(DesktopContrastColor(standard: Color(desktopHex: standard), increased: Color(desktopHex: increased)))
    }
}

private struct DesktopContrastColor: ShapeStyle, Hashable {
    let standard: Color
    let increased: Color

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let color = environment.colorSchemeContrast == .increased ? increased : standard
        return color.resolve(in: environment)
    }
}

extension Color {
    init(desktopHex: UInt32) {
        self.init(.sRGB, red: Double((desktopHex >> 16) & 255) / 255,
                  green: Double((desktopHex >> 8) & 255) / 255,
                  blue: Double(desktopHex & 255) / 255)
    }
}

extension View {
    func desktopCard(cornerRadius: CGFloat = 15) -> some View {
        background(DesktopPalette.surface, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(DesktopPalette.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

struct DesktopActionStyle: ButtonStyle {
    enum Emphasis { case primary, secondary, install, attention }
    var emphasis: Emphasis = .secondary
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let colors = colors(for: emphasis)
        return configuration.label
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundStyle(colors.ink)
            .background {
                shape.fill(colors.fill).opacity(configuration.isPressed ? 0.72 : 1)
            }
            .overlay { shape.strokeBorder(colors.border, lineWidth: 1) }
            .opacity(enabled ? 1 : 0.46)
    }

    private func colors(for emphasis: Emphasis) -> (fill: AnyShapeStyle, ink: Color, border: Color) {
        switch emphasis {
        case .primary:
            let gradient = LinearGradient(colors: [Color(desktopHex: 0xF6CE79), Color(desktopHex: 0xEFC164)],
                                          startPoint: .top, endPoint: .bottom)
            return (AnyShapeStyle(gradient), Color(desktopHex: 0x37290C),
                    DesktopPalette.contrastColor(0xD0A04A, increased: 0x8A652B))
        case .secondary:
            return (AnyShapeStyle(DesktopPalette.surface), DesktopPalette.ink, DesktopPalette.sourceBorder)
        case .install:
            return (AnyShapeStyle(Color(desktopHex: 0xFAE9BF)), Color(desktopHex: 0x584315),
                    DesktopPalette.contrastColor(0xE0C98C, increased: 0x8A652B))
        case .attention:
            return (AnyShapeStyle(Color(desktopHex: 0xFFF4D5)), Color(desktopHex: 0x78500B),
                    DesktopPalette.contrastColor(0xE9D29F, increased: 0x8A652B))
        }
    }
}

struct DesktopHeading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(DesktopPalette.ink)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.body)
                .foregroundStyle(DesktopPalette.mutedInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DesktopSectionTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .foregroundStyle(DesktopPalette.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

struct DesktopInlineNotice: View {
    let text: String
    var symbol = "exclamationmark.triangle"

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(DesktopPalette.accentInk)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(11)
            .background(Color(desktopHex: 0xF9F2DF), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct DesktopEmptyCard<Actions: View>: View {
    let title: String
    let message: String
    let symbol: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                description.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                actions()
            }
            VStack(alignment: .leading, spacing: 12) {
                description
                actions()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .desktopCard()
    }

    private var description: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(DesktopPalette.accentInk)
                .frame(width: 36, height: 36)
                .background(Color(desktopHex: 0xFBEFCD), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(DesktopPalette.ink)
                Text(message).font(.callout).foregroundStyle(DesktopPalette.mutedInk)
            }
        }
    }
}

struct DesktopMark: View {
    var tool: ClientTool? = nil
    var size: CGFloat = 40

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24)
        Group {
            if let mark = Self.marks[tool?.rawValue ?? "beebridge"] {
                Image(nsImage: mark).resizable().scaledToFit().padding(size * iconInset)
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundStyle(tool == .claude ? Color(desktopHex: 0xA14D34) : DesktopPalette.accentInk)
            }
        }
        .frame(width: size, height: size)
        .background(tool == .claude ? Color(desktopHex: 0xFCF0E7) : DesktopPalette.surface, in: shape)
        .clipShape(shape)
        .overlay {
            let border = tool == .claude ? DesktopPalette.contrastColor(0xF0DACB, increased: 0x858B7E) : DesktopPalette.border
            shape.strokeBorder(border, lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    private var iconInset: CGFloat {
        switch tool {
        case .codex: return 0.04
        case .claude: return 0.22
        case nil: return 0
        }
    }

    private var fallbackSymbol: String {
        switch tool {
        case .codex: return "terminal"
        case .claude: return "sun.max"
        case nil: return "point.3.connected.trianglepath.dotted"
        }
    }

    // The template uses the official B silhouette with transparent cutouts at 1× and 2×.
    static let menuBarImage: NSImage? = {
        let image = loadMark("BeeBridgeMenuBarTemplate", withExtension: "tiff")
        image?.isTemplate = true
        return image
    }()

    static let workBuddyImage = loadMark("workbuddy", withExtension: "png")

    private static let marks: [String: NSImage] = {
        let files = [("beebridge", "png"), ("codex", "svg"), ("claude", "svg")]
        return Dictionary(uniqueKeysWithValues: files.compactMap { name, ext in
            guard let image = loadMark(name, withExtension: ext) else { return nil }
            return (name, image)
        })
    }()

    private static func loadMark(_ name: String, withExtension ext: String) -> NSImage? {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: name, withExtension: ext, subdirectory: "Assets")
                ?? bundle.url(forResource: name, withExtension: ext) else { return nil }
        return NSImage(contentsOf: url)
    }
}

struct DesktopAvatar: View {
    let name: String?
    var size: CGFloat = 34

    var body: some View {
        Group {
            if let initial = name?.trimmingCharacters(in: .whitespacesAndNewlines).first {
                Text(String(initial)).font(.system(size: size * 0.45, weight: .semibold))
            } else {
                Image(systemName: "person").font(.system(size: size * 0.42, weight: .medium))
            }
        }
        .foregroundStyle(Color(desktopHex: 0x455440))
        .frame(width: size, height: size)
        .background(
            LinearGradient(colors: [Color(desktopHex: 0xDDE5CE), Color(desktopHex: 0xB7C9BB)],
                           startPoint: .topTrailing, endPoint: .bottomLeading),
            in: Circle()
        )
        .overlay {
            Circle().strokeBorder(DesktopPalette.contrastColor(0xA9BAA5, increased: 0x687764), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

extension ClientTool {
    var vendorLabel: String { self == .codex ? "OpenAI · App / CLI" : "Anthropic · CLI" }
    var protocolLabel: String { self == .codex ? "Responses" : "Messages" }
    var officialLabel: String { self == .codex ? "OpenAI 官方配置" : "Anthropic 官方配置" }
    var bridgeEndpoint: String { self == .codex ? "https://api.beeaicloud.com/v1" : "https://api.beeaicloud.com" }
    var installerLabel: String { self == .codex ? "Codex 中国 · 磁盘映像" : "Anthropic · 原生安装程序" }
}

extension ToolSource {
    var desktopLabel: String {
        switch self {
        case .official: return "官方"
        case .bee: return "蜂桥"
        case .other: return "其他服务"
        case .unknown: return "待确认"
        case .conflict: return "配置冲突"
        }
    }
}

extension DesktopPage {
    var title: String {
        switch self {
        case .home: return "连接中心"
        case .usage: return "账户用量"
        case .history: return "切换记录"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "slider.horizontal.3"
        case .usage: return "chart.bar.xaxis"
        case .history: return "clock.arrow.circlepath"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .home: return "1"
        case .usage: return "2"
        case .history: return "3"
        }
    }
}

extension DesktopAccountInfo {
    var displayName: String { name.isEmpty ? "蜂桥账户" : name }
}

func desktopSyncTime(_ date: Date) -> String {
    date.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
}

func desktopCount(_ value: Int64?) -> String {
    value?.formatted(.number.locale(Locale(identifier: "en_US"))) ?? "—"
}
