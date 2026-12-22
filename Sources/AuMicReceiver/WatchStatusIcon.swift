import AppKit

enum WatchStatusIcon: CaseIterable {
    case off, enabled

    var accessibilityLabel: String {
        switch self {
        case .off: "AuMic，手表收音模式已关闭"
        case .enabled: "AuMic，手表收音模式已开启"
        }
    }

    @MainActor var image: NSImage { self == .off ? Self.offImage : Self.enabledImage }

    @MainActor private static let offImage = makeImage(showMicrophone: false)
    @MainActor private static let enabledImage = makeImage(showMicrophone: true)

    /// Compose the original Apple Watch symbol and its optional microphone as one template.
    @MainActor private static func makeImage(showMicrophone: Bool) -> NSImage {
        let watch = NSImage(systemSymbolName: "applewatch", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
        let microphone = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .semibold))
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            if let watch {
                watch.draw(at: NSPoint(x: (rect.width - watch.size.width) / 2,
                                       y: (rect.height - watch.size.height) / 2),
                           from: .zero, operation: .sourceOver, fraction: 1)
            }
            if showMicrophone, let microphone {
                microphone.draw(at: NSPoint(x: (rect.width - microphone.size.width) / 2 - 0.35,
                                             y: (rect.height - microphone.size.height) / 2),
                                from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
