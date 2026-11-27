import Testing
@testable import BarkCore

@Test func transcriptTailKeepsOnlyNewestFourWords() {
    #expect(TranscriptTail.latestWords("one two three four five six") == ["three", "four", "five", "six"])
}

@Test func transcriptTailPreservesPunctuationAndCollapsesWhitespace() {
    #expect(TranscriptTail.latestWords("  hello,\n  world\tagain!  ") == ["hello,", "world", "again!"])
}

@Test func transcriptTailHandlesShortAndEmptyInput() {
    #expect(TranscriptTail.latestWords("one two") == ["one", "two"])
    #expect(TranscriptTail.latestWords(" \n\t ") == [])
    #expect(TranscriptTail.latestWords("one two", count: 0) == [])
}

@Test func transcriptTailRecognizesContiguousWordSubsequence() {
    #expect(TranscriptTail.isContiguousWordSubsequence(["two", "three"], of: ["one", "two", "three", "four"]))
    #expect(TranscriptTail.isContiguousWordSubsequence(["one", "two"], of: ["one", "two", "three"]))
    #expect(!TranscriptTail.isContiguousWordSubsequence(["two", "four"], of: ["one", "two", "three", "four"]))
    #expect(!TranscriptTail.isContiguousWordSubsequence([], of: ["one"]))
}

@Test func transcriptTailMergeAppendsAcrossExactOverlap() {
    #expect(TranscriptTail.mergedTrailingWords(
        current: ["one", "two", "three", "four"],
        incoming: ["two", "three", "four", "five"]
    ) == ["two", "three", "four", "five"])
}

@Test func transcriptTailMergeReplacesRevisedOverlapWithoutDuplicating() {
    #expect(TranscriptTail.mergedTrailingWords(
        current: ["hello", "wur"],
        incoming: ["hello", "world"]
    ) == ["hello", "world"])
}

@Test func transcriptTailMergeKeepsTailDuringPauseTruncation() {
    #expect(TranscriptTail.mergedTrailingWords(
        current: ["one", "two", "three", "four"],
        incoming: ["two", "three"]
    ) == ["one", "two", "three", "four"])
}

@Test func transcriptTailMergeAppendsAfterPauseWithoutOverlap() {
    #expect(TranscriptTail.mergedTrailingWords(
        current: ["one", "two", "three", "four"],
        incoming: ["five", "six"]
    ) == ["three", "four", "five", "six"])
}

@Test func transcriptTailMergeCanRejectNoiseWhenNewWordsAreDisallowed() {
    #expect(TranscriptTail.mergedTrailingWords(
        current: ["one", "two", "three", "four"],
        incoming: ["noise"],
        allowNewWords: false
    ) == ["one", "two", "three", "four"])
    #expect(TranscriptTail.mergedTrailingWords(
        current: ["one", "two", "three", "four"],
        incoming: ["three", "four", "noise"],
        allowNewWords: false
    ) == ["one", "two", "three", "four"])
}

@Test func transcriptTailMergeCanRejectInitialNoise() {
    #expect(TranscriptTail.mergedTrailingWords(
        current: [],
        incoming: ["noise"],
        allowNewWords: false
    ) == [])
    #expect(TranscriptTail.mergedTrailingWords(
        current: [],
        incoming: ["speech"],
        allowNewWords: true
    ) == ["speech"])
}
