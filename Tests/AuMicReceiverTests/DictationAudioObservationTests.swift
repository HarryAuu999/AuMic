import Testing
@testable import AuMicReceiver

@Test func tracksOnlyANewReaderOnTheWatchInput() {
    let background = DictationAudioClient(object: 10, pid: 100)
    let dictation = DictationAudioClient(object: 11, pid: 101)
    let baseline = DictationAudioSnapshot(readers: [background], watchReaders: [])
    let wrongRoute = DictationAudioSnapshot(readers: [background, dictation], watchReaders: [])
    let divertedBackground = DictationAudioSnapshot(readers: [background], watchReaders: [background])
    let onWatchInput = DictationAudioSnapshot(readers: [background, dictation], watchReaders: [dictation])

    #expect(wrongRoute.startedReader(since: baseline) == nil)
    #expect(divertedBackground.startedReader(since: baseline) == nil)
    #expect(onWatchInput.startedReader(since: baseline) == dictation)
    #expect(!onWatchInput.hasStopped(dictation))
    #expect(!wrongRoute.hasStopped(dictation))
    #expect(!divertedBackground.hasStopped(dictation))
    #expect(baseline.hasStopped(dictation))
}
