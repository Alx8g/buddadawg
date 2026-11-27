import AppKit
import BarkCore

/// Live partial transcript while dictating: a borderless, click-through pill above
/// the Grain Horizon glow showing only the newest few words. Purely cosmetic — the
/// authoritative text still comes from the final transcription on fn release.
final class PartialHUD {
    private let panel: NSPanel
    private let label: NSTextField
    private let container = NSView(frame: .zero)

    private static let visibleWordCount = 4
    private static let wordAlphas: [CGFloat] = [0.34, 0.54, 0.78, 1.0]
    private static let horizontalPadding: CGFloat = 12
    private static let verticalPadding: CGFloat = 6
    private static let pillHeight: CGFloat = 32
    private static let newWordsMinimumConfidence: Float = 0.7

    private var targetTail = ""

    init() {
        panel = NSPanel(contentRect: .zero,
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        label = NSTextField(labelWithString: "")
        label.isEditable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        label.alignment = .center
        label.autoresizingMask = [.width]

        container.wantsLayer = true
        container.layer?.cornerRadius = Self.pillHeight / 2
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        container.addSubview(label)
        panel.contentView = container
    }

    /// Shows the newest words in `text` (empty hides). Updates are word-granular:
    /// the fast rolling decode supplies the liveness, while the HUD itself avoids a
    /// character-by-character repaint loop. Older words fade toward the leading edge
    /// and excess leading words fall away entirely rather than becoming ellipsis.
    func show(_ text: String, confidence: Float = 1, hasRecentVoiceActivity: Bool = true) {
        // Preview punctuation is intentionally dropped: ASR often revises ","/"." after
        // the following phrase arrives, and those cosmetic corrections otherwise repaint
        // the whole pill even though the visible words did not change.
        let words = TranscriptTail.latestWords(text, count: Self.visibleWordCount)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty, NSScreen.main ?? NSScreen.screens.first != nil else {
            hide()
            return
        }

        let currentWords = targetTail.split(whereSeparator: \.isWhitespace).map(String.init)
        let allowNewWords =
            hasRecentVoiceActivity && confidence >= Self.newWordsMinimumConfidence
        let mergedWords = TranscriptTail.mergedTrailingWords(
            current: currentWords,
            incoming: words,
            count: Self.visibleWordCount,
            allowNewWords: allowNewWords
        )
        let newTarget = mergedWords.joined(separator: " ")
        guard newTarget != targetTail else { return }
        targetTail = newTarget
        render()
    }

    func hide() {
        targetTail = ""
        panel.orderOut(nil)
        label.attributedStringValue = NSAttributedString(string: "")
    }

    private func render() {
        let words = targetTail.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, let screen = NSScreen.main ?? NSScreen.screens.first else {
            panel.orderOut(nil)
            return
        }

        let maxWidth = min(360, max(220, screen.frame.width * 0.36))
        // Keep several points of slack beyond AppKit's measured glyph width. Attributed
        // string measurement is tight enough that the final glyph can clip after rounding.
        let safetySlack: CGFloat = 8
        let (attributed, naturalWidth) = fittingAttributedString(
            words: words,
            maxTextWidth: maxWidth - Self.horizontalPadding * 2 - safetySlack
        )
        let width = min(maxWidth, max(44, naturalWidth + Self.horizontalPadding * 2 + safetySlack))
        // The center stays fixed. Width still hugs the visible words, but the pill no
        // longer jumps sideways or clips its newest word while animating between sizes.
        let frame = NSRect(x: screen.frame.midX - width / 2,
                           y: screen.frame.minY + Overlay.height + 10,
                           width: width, height: Self.pillHeight)
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        label.frame = NSRect(x: Self.horizontalPadding,
                             y: Self.verticalPadding - 1,
                             width: width - Self.horizontalPadding * 2,
                             height: Self.pillHeight - Self.verticalPadding * 2)
        label.attributedStringValue = attributed
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// Builds the centered faded word tail. If four words cannot fit inside the
    /// pill — usually because of an unusually long word — leading words fall away
    /// entirely rather than turning into ellipsis or wrapping into a paragraph.
    private func fittingAttributedString(words: [String], maxTextWidth: CGFloat)
        -> (NSAttributedString, CGFloat)
    {
        var visible = words
        while visible.count > 1 {
            let candidate = attributed(words: visible)
            let width = ceil(candidate.size().width)
            if width <= maxTextWidth { return (candidate, width) }
            visible.removeFirst()
        }
        let candidate = attributed(words: visible)
        return (candidate, ceil(candidate.size().width))
    }

    private func attributed(words: [String]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping
        let alphas = Array(Self.wordAlphas.suffix(words.count))
        for (index, word) in words.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: " ", attributes: [
                    .font: label.font as Any,
                    .paragraphStyle: paragraph,
                ]))
            }
            result.append(NSAttributedString(string: word, attributes: [
                .font: label.font as Any,
                .foregroundColor: NSColor.white.withAlphaComponent(alphas[index]),
                .paragraphStyle: paragraph,
            ]))
        }
        return result
    }
}
