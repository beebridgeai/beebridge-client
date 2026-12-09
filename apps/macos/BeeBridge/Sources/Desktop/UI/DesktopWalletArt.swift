import SwiftUI

struct DesktopWalletBackground: View {
    private let highlight = Color(desktopHex: 0x52533A)

    var body: some View {
        LinearGradient(stops: [
            .init(color: Color(desktopHex: 0x262B25), location: 0),
            .init(color: Color(desktopHex: 0x30372D), location: 0.63),
            .init(color: Color(desktopHex: 0x33392E), location: 1),
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
        .overlay {
            EllipticalGradient(colors: [highlight, highlight.opacity(0)],
                               center: UnitPoint(x: 0.93, y: 0.02), endRadiusFraction: 0.56)
        }
        .accessibilityHidden(true)
    }
}

struct DesktopWalletArt: View {
    var body: some View {
        Canvas { context, size in
            let scale = size.width / 320
            var drawing = context
            drawing.translateBy(x: 0, y: (size.height - 156 * scale) / 2)
            drawing.scaleBy(x: scale, y: scale)
            drawSun(in: drawing)
            drawWaves(in: drawing)
            drawBridge(in: drawing, rear: true)
            drawBridge(in: drawing, rear: false)
        }
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.26)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private let brass = Color(desktopHex: 0xE7C782)

    private func drawSun(in context: GraphicsContext) {
        var sun = context
        sun.clip(to: Path(ellipseIn: CGRect(x: 205, y: 23, width: 48, height: 48)))
        for y in stride(from: 23.0, to: 72.0, by: 2.8) {
            sun.stroke(line(from: CGPoint(x: 205, y: y), to: CGPoint(x: 253, y: y)),
                       with: .color(Color(desktopHex: 0xECBF64).opacity(0.34)), lineWidth: 0.8)
        }
    }

    private func drawWaves(in context: GraphicsContext) {
        for row in 0..<16 {
            let y = 76 + Double(row) * 3
            var wave = Path()
            wave.move(to: CGPoint(x: -12, y: y + 22))
            wave.addQuadCurve(to: CGPoint(x: 112, y: y + 18), control: CGPoint(x: 48, y: y - 5))
            wave.addQuadCurve(to: CGPoint(x: 332, y: y - 28), control: CGPoint(x: 165, y: y + 42))
            context.stroke(wave, with: .color(Color(desktopHex: 0xBDAC75).opacity(0.16)), lineWidth: 0.55)
        }
    }

    private func drawBridge(in context: GraphicsContext, rear: Bool) {
        var drawing = context
        if rear { drawing.translateBy(x: 8, y: -5) }
        let metal = rear ? Color(desktopHex: 0xF4D38D).opacity(0.49) : brass
        let cableColor = rear ? Color(desktopHex: 0xF2CF87).opacity(0.30) : Color(desktopHex: 0xE9C889).opacity(0.67)
        let spans: [(start: CGPoint, end: CGPoint, controlY: Double)] = [
            (CGPoint(x: -32, y: 109), CGPoint(x: 121, y: 22), 150),
            (CGPoint(x: 121, y: 22), CGPoint(x: 255, y: 42), 118),
            (CGPoint(x: 255, y: 42), CGPoint(x: 339, y: 80), 95)
        ]
        for span in spans {
            var cable = Path()
            cable.move(to: span.start)
            cable.addQuadCurve(to: span.end, control: CGPoint(x: (span.start.x + span.end.x) / 2, y: span.controlY))
            drawing.stroke(cable, with: .color(metal), lineWidth: rear ? 0.8 : 1.25)
            for segment in 1..<12 {
                let t = Double(segment) / 12
                let x = span.start.x + (span.end.x - span.start.x) * t
                let y = (1 - t) * (1 - t) * span.start.y + 2 * (1 - t) * t * span.controlY + t * t * span.end.y
                drawing.stroke(line(from: CGPoint(x: x, y: y), to: CGPoint(x: x, y: deck(x))),
                               with: .color(cableColor), lineWidth: 0.55)
            }
        }
        let towers = [(x: 121.0, top: 22.0, width: 6.2), (x: 255.0, top: 42.0, width: 3.8)]
        for tower in towers {
            let footing = deck(tower.x) + 15
            var pylon = Path()
            pylon.move(to: CGPoint(x: tower.x - tower.width, y: footing))
            pylon.addLine(to: CGPoint(x: tower.x - 2, y: tower.top))
            pylon.addLine(to: CGPoint(x: tower.x + 2, y: tower.top))
            pylon.addLine(to: CGPoint(x: tower.x + tower.width, y: footing))
            pylon.closeSubpath()
            drawing.fill(pylon, with: .color(Color(desktopHex: 0x33372E)))
            drawing.stroke(pylon, with: .color(metal), lineWidth: 0.85)
            drawing.stroke(line(from: CGPoint(x: tower.x, y: tower.top + 4), to: CGPoint(x: tower.x, y: footing)),
                           with: .color(cableColor), lineWidth: 0.65)
        }
        for offset in [0.0, 4.0] {
            drawing.stroke(line(from: CGPoint(x: -18, y: deck(-18) + offset), to: CGPoint(x: 335, y: deck(335) + offset)),
                           with: .color(metal), lineWidth: offset == 0 ? 1.4 : 0.7)
        }
    }

    private func deck(_ x: Double) -> Double { 148 - x * 0.179 }

    private func line(from start: CGPoint, to end: CGPoint) -> Path {
        Path { path in
            path.move(to: start)
            path.addLine(to: end)
        }
    }
}
