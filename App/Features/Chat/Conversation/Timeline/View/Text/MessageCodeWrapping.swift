import CoreText

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// Narrow the native line fragment at a preferred break instead of inserting
/// invisible characters or line feeds. TextKit selection, syntax highlighting
/// and native Copy all continue to use the original UTF-16 offsets.
final class MessageCodeWrapping {
    let text: NSAttributedString
    private let breaks: IndexSet
    private let typesetter: CTTypesetter
    private let source: NSString

    // Break after separators, but before member access and binary operators.
    // In particular, keep decimal points, ++, -- and compound operators intact.
    private static let opportunities = try! NSRegularExpression(
        pattern:
            #"(?<=[,;])(?=[^\s,;])|(?<=[\p{ID_Continue}$)\]}])(?=\?\.|\.(?=[$_\p{ID_Start}])|::|->|&&|\|\||\?\?|[!=<>]=+|\+(?!\+)|-(?!-)|[*/%=])|(?<=\S)[ \t]+"#
    )

    init(_ highlighted: NSAttributedString, width: CGFloat, column: CGFloat) {
        let value = NSMutableAttributedString(attributedString: highlighted)
        let string = value.string as NSString
        source = string
        var start = 0
        while start < string.length {
            let range = string.lineRange(for: NSRange(location: start, length: 0))
            var columns = 0
            var end = start
            while end < NSMaxRange(range) {
                let character = string.character(at: end)
                guard character == 32 || character == 9 else { break }
                columns += character == 9 ? 8 - columns % 8 : 1
                end += 1
            }
            let paragraph =
                value.attribute(.paragraphStyle, at: start, effectiveRange: nil)
                as! NSParagraphStyle
            let style = paragraph.mutableCopy() as! NSMutableParagraphStyle
            let indent = min(width * 0.35, CGFloat(columns) * column)
            style.lineBreakMode = .byCharWrapping
            style.headIndent = min(indent + 2 * column, max(0, width - column))
            if columns > 0, indent < CGFloat(columns) * column {
                // Compress only the indentation of deeply nested code. Preserve
                // every space and tab in storage, even on a very narrow screen.
                let advance = indent / CGFloat(columns)
                style.defaultTabInterval = advance * 8
                value.addAttribute(
                    .kern, value: advance - column,
                    range: NSRange(location: start, length: end - start))
            }
            value.addAttribute(.paragraphStyle, value: style, range: range)
            start = NSMaxRange(range)
        }
        var opportunities = IndexSet()
        Self.opportunities.enumerateMatches(
            in: value.string, range: NSRange(location: 0, length: value.length)
        ) {
            match, _, _ in
            if let match { opportunities.insert(NSMaxRange(match.range)) }
        }
        breaks = opportunities
        text = value
        typesetter = CTTypesetterCreateWithAttributedString(value)
    }

    func lineWidth(from start: Int, available: CGFloat) -> CGFloat {
        guard start < text.length, available > 0, !breaks.isEmpty else { return available }
        let end = start + CTTypesetterSuggestClusterBreak(typesetter, start, available)
        guard end > start, end < text.length,
            source.character(at: end - 1) != 10, source.character(at: end) != 10,
            let point = breaks.integerLessThanOrEqualTo(end), point > start, point < end
        else { return available }
        let line = CTTypesetterCreateLine(
            typesetter, CFRange(location: start, length: point - start))
        return min(available, max(1, ceil(CTLineGetTypographicBounds(line, nil, nil, nil))))
    }
}

/// The measurement graph and both selectable native code views must use the
/// same line fragments. SwiftUI cannot supply custom TextKit break positions.
final class MessageCodeTextContainer: NSTextContainer {
    var wrapping: MessageCodeWrapping?
    override var isSimpleRectangularTextContainer: Bool { false }

    override func lineFragmentRect(
        forProposedRect proposedRect: CGRect, at characterIndex: Int,
        writingDirection baseWritingDirection: NSWritingDirection,
        remaining remainingRect: UnsafeMutablePointer<CGRect>?
    ) -> CGRect {
        var fragment = super.lineFragmentRect(
            forProposedRect: proposedRect, at: characterIndex,
            writingDirection: baseWritingDirection, remaining: remainingRect)
        if let wrapping {
            fragment.size.width = wrapping.lineWidth(
                from: characterIndex, available: fragment.width)
        }
        return fragment
    }
}
