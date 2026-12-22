import SwiftUI
import WidgetKit
import UIKit

private struct Entry: TimelineEntry {
    let date = Date()
}

private struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry() }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry()], policy: .never))
    }
}

// Transparent outline of AuMicIcon-2. A solid image loses all detail when
// watchOS maps every opaque pixel in an accent group to the same color.
private struct AuMicOutline: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 550, y: 0))
        p.addCurve(to: CGPoint(x: 634, y: 335), control1: CGPoint(x: 585, y: 210), control2: CGPoint(x: 600, y: 326))
        p.addCurve(to: CGPoint(x: 750, y: 263), control1: CGPoint(x: 670, y: 342), control2: CGPoint(x: 717, y: 260))
        p.addCurve(to: CGPoint(x: 1024, y: 355), control1: CGPoint(x: 805, y: 302), control2: CGPoint(x: 872, y: 565))
        p.move(to: CGPoint(x: 210, y: 565))
        p.addCurve(to: CGPoint(x: 530, y: 332), control1: CGPoint(x: 95, y: 300), control2: CGPoint(x: 377, y: 171))
        p.addCurve(to: CGPoint(x: 720, y: 796), control1: CGPoint(x: 662, y: 500), control2: CGPoint(x: 859, y: 604))
        p.addLine(to: CGPoint(x: 844, y: 1060))
        p.move(to: CGPoint(x: 0, y: 695))
        p.addCurve(to: CGPoint(x: 390, y: 857), control1: CGPoint(x: 325, y: 417), control2: CGPoint(x: 561, y: 685))
        p.addLine(to: CGPoint(x: 211, y: 1050))
        p.move(to: CGPoint(x: 429, y: 823))
        p.addLine(to: CGPoint(x: 602, y: 1050))
        p.move(to: CGPoint(x: 435, y: 426))
        p.addQuadCurve(to: CGPoint(x: 661, y: 712), control: CGPoint(x: 416, y: 660))
        p.move(to: CGPoint(x: 550, y: 454))
        p.addQuadCurve(to: CGPoint(x: 668, y: 594), control: CGPoint(x: 548, y: 567))
        return p.strokedPath(.init(lineWidth: 53, lineCap: .round, lineJoin: .round))
            .applying(CGAffineTransform(scaleX: rect.width / 1024, y: rect.height / 1024))
    }
}

private struct Launcher: View {
    @Environment(\.widgetRenderingMode) private var rendering
    @Environment(\.widgetFamily) private var family
    private let blue = Color(red: 0.21, green: 0.45, blue: 0.86)

    private static let artwork: UIImage? = {
        guard let url = Bundle.main.url(forResource: "AuMicIcon", withExtension: "png"),
              let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }()

    @ViewBuilder private var logo: some View {
        if rendering == .fullColor, let artwork = Self.artwork {
            Image(uiImage: artwork).renderingMode(.original).resizable().scaledToFit().clipShape(Circle())
        } else {
            AuMicOutline().clipShape(Circle()).foregroundStyle(.white)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let scale = min(size.width / 188, size.height / 74)
            if family == .accessoryCircular {
                let side = min(size.width, size.height)
                logo.frame(width: side, height: side)
                    .overlay(Circle().strokeBorder(blue, lineWidth: side * 0.055).widgetAccentable())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .center, spacing: 8 * scale) {
                    logo.frame(width: 34 * scale, height: 34 * scale)
                    Text("AuMic").font(.system(size: 17 * scale, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    Image(systemName: "mic").font(.system(size: 20 * scale, weight: .semibold))
                        .frame(width: 40 * scale, height: 40 * scale)
                        .background {
                            if rendering == .fullColor { Circle().fill(blue) }
                            else { Circle().strokeBorder(lineWidth: 1.5 * scale).widgetAccentable() }
                        }
                }
                .foregroundStyle(.white)
                .padding(.leading, 10 * scale).padding(.trailing, 11 * scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .containerBackground(for: .widget) {
            if family == .accessoryRectangular {
                LinearGradient(colors: [Color(red: 0.15, green: 0.24, blue: 0.36),
                                        Color(red: 0.08, green: 0.13, blue: 0.21)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("打开 AuMic")
        .widgetURL(URL(string: "aumic://open"))
    }
}

@main
struct AuMicEntry: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AuMicEntry", provider: Provider()) { _ in Launcher() }
            .configurationDisplayName("AuMic")
            .description("打开手表麦克风。")
            .supportedFamilies([.accessoryCircular, .accessoryRectangular])
            .contentMarginsDisabled()
    }
}
