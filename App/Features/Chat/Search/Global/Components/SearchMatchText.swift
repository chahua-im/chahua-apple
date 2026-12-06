import SwiftUI

struct SearchMatchText: View {
    let text: String
    let query: String

    var body: some View {
        Text(Self.highlighted(text, query: query))
            .accessibilityLabel(Text(verbatim: text))
    }

    static func highlighted(_ text: String, query: String) -> AttributedString {
        guard var match = GlobalSearchMatch.range(in: text, for: query) else {
            return AttributedString(text)
        }

        let source = text as NSString
        var result = AttributedString()
        var start = text.startIndex
        while true {
            // Foundation may match only part of a composed character (for example, a base emoji).
            // Expand the style, not the text, so one grapheme never spans multiple runs.
            let composed = source.rangeOfComposedCharacterSequences(for: NSRange(match, in: text))
            guard let range = Range(composed, in: text) else { return AttributedString(text) }
            result += AttributedString(text[start..<range.lowerBound])
            var bold = AttributedString(text[range])
            bold.inlinePresentationIntent = .stronglyEmphasized
            result += bold
            start = range.upperBound
            guard let next = GlobalSearchMatch.range(in: text, for: query, from: start) else {
                break
            }
            match = next
        }
        result += AttributedString(text[start...])
        return result
    }
}
