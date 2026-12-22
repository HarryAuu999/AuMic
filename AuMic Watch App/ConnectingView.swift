import SwiftUI

struct ConnectingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @State private var startedAt = Date.now

    var body: some View {
        GeometryReader { screen in
            let centerX = screen.size.width / 2
            let centerY = screen.size.height / 2
            TimelineView(.animation(paused: reduceMotion || dimmed)) { timeline in
                let elapsed = max(0, timeline.date.timeIntervalSince(startedAt))
                Canvas { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    for tick in 0..<9 {
                        let angle = Double(tick) * 2 * .pi / 9
                        let x = cos(angle)
                        let y = sin(angle)
                        var line = Path()
                        line.move(to: CGPoint(x: center.x + 8 * x, y: center.y + 8 * y))
                        line.addLine(to: CGPoint(x: center.x + 12 * x, y: center.y + 12 * y))
                        context.opacity = tickOpacity(tick, elapsed: elapsed)
                        context.stroke(line, with: .color(Color(red: 163.0 / 255, green: 190.0 / 255, blue: 230.0 / 255)),
                                       style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                }
            }
            .frame(width: 26, height: 26)
            .position(x: centerX, y: centerY + 6)
            .accessibilityHidden(true)

            Text("连接中")
                .font(.system(size: screen.size.width < 200 ? 14 : 15, weight: .medium))
                .foregroundStyle(Color(red: 246.0 / 255, green: 247.0 / 255, blue: 248.0 / 255))
                .position(x: centerX, y: centerY + 37)
        }
        .ignoresSafeArea()
    }

    /// V1 connect-pulse: 900 ms per cycle, with neighboring ticks 100 ms apart.
    private func tickOpacity(_ tick: Int, elapsed: TimeInterval) -> Double {
        if reduceMotion || dimmed { return 0.24 + Double(tick) * 0.085 }
        let phase = (elapsed + Double(tick) * 0.1).truncatingRemainder(dividingBy: 0.9) / 0.9
        if phase < 0.70 { return 1 - 0.77 * phase / 0.70 }
        if phase < 0.88 { return 0.23 }
        return 0.23 + 0.77 * (phase - 0.88) / 0.12
    }
}
