import Testing
@testable import AuMicReceiver

@Test @MainActor func menuBarWatchHasTwoDifferentTemplatesOfEqualSize() {
    let off = WatchStatusIcon.off.image
    let enabled = WatchStatusIcon.enabled.image

    #expect(WatchStatusIcon.allCases.count == 2)
    #expect(off.size == enabled.size)
    #expect(off.isTemplate && enabled.isTemplate)
    #expect(off.tiffRepresentation != enabled.tiffRepresentation)
}
