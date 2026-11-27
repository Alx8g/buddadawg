import Foundation

/// Display-oriented excerpting for live partial transcripts. Kept pure so the exact
/// word-window behavior is testable without AppKit or a running event tap.
public enum TranscriptTail {
    /// The newest whitespace-delimited words in speaking order. Punctuation remains
    /// attached to its word; collapsed whitespace is intentional because the HUD is
    /// a single-line preview, not the authoritative transcript.
    public static func latestWords(_ text: String, count: Int = 4) -> [String] {
        guard count > 0 else { return [] }
        return text.split(whereSeparator: \.isWhitespace).suffix(count).map(String.init)
    }

    /// Whether `needle` appears as one contiguous run of whole words inside `haystack`.
    /// Used to distinguish a rolling ASR window that merely lost speech from a genuine
    /// transcription revision.
    public static func isContiguousWordSubsequence(_ needle: [String], of haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { start in
            haystack[start..<(start + needle.count)].elementsEqual(needle)
        }
    }

    /// Merge the newest rolling-window transcript into the visible tail as a continuous
    /// stream. Exact suffix/prefix overlaps append only new words; a mismatch in the
    /// final overlapping word is treated as an ASR revision and replaced. New trailing
    /// words are accepted only when `allowNewWords` is true, so noise decoded during a
    /// silent period cannot keep the cosmetic preview moving.
    public static func mergedTrailingWords(
        current: [String], incoming: [String], count: Int = 4,
        allowNewWords: Bool = true
    ) -> [String] {
        guard count > 0 else { return [] }
        guard !incoming.isEmpty else { return Array(current.suffix(count)) }
        guard !current.isEmpty else {
            guard allowNewWords else { return [] }
            return Array(incoming.suffix(count))
        }

        // A shorter transcript already contained in the current tail is missing
        // evidence from a rolling window, not a deletion caused by the user pausing.
        if incoming.count < current.count,
           isContiguousWordSubsequence(incoming, of: current) {
            return Array(current.suffix(count))
        }

        let overlapLimit = min(current.count, incoming.count)
        if overlapLimit > 0 {
            for length in stride(from: overlapLimit, through: 1, by: -1) {
                if current.suffix(length).elementsEqual(incoming.prefix(length)) {
                    let newSuffix = incoming.dropFirst(length)
                    guard !newSuffix.isEmpty else { return Array(current.suffix(count)) }
                    guard allowNewWords else { return Array(current.suffix(count)) }
                    return Array((current + newSuffix).suffix(count))
                }
            }

            // ASR previews often revise the newest overlapping word ("wur" -> "world").
            // If all but the final overlapping word match, replace the overlap with the
            // incoming version instead of appending a duplicate fragment.
            for length in stride(from: overlapLimit, through: 2, by: -1) {
                let currentStem = current.suffix(length).dropLast()
                let incomingStem = incoming.prefix(length).dropLast()
                if currentStem.elementsEqual(incomingStem) {
                    // A same-length replacement is a revision of already-previewed speech
                    // and may continue during a pause. Additional trailing words are new
                    // speech evidence and follow the same gate as ordinary appends.
                    guard incoming.count <= length || allowNewWords else {
                        return Array(current.suffix(count))
                    }
                    return Array((current.dropLast(length) + incoming).suffix(count))
                }
            }
        }

        // No usable overlap: the rolling window restarted after a pause. Append only when
        // the caller has independent evidence that this is real new speech. Otherwise this
        // may be an ASR hallucination produced by noise during silence, so keep the old tail.
        guard allowNewWords else { return Array(current.suffix(count)) }
        return Array((current + incoming).suffix(count))
    }
}
