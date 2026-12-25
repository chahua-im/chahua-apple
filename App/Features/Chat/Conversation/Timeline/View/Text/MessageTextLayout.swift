import CoreText
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

struct MessageCodeGeometry: Equatable {
    let characterIndex: Int
    let frame: CGRect
    let fullHeight: CGFloat
    let wraps: Bool
}

struct MessageTextFold: Equatable {
    let expanded: Bool
    let frame: CGRect
    let visibleLength: Int?

    var label: String {
        expanded ? AppLanguage.localized("Show less") : AppLanguage.localized("Show more")
    }
    var symbol: String { expanded ? "chevron.up" : "chevron.down" }
}

struct MessageTextGeometry: Equatable {
    let size: CGSize
    let containerWidth: CGFloat
    let bodyBounds: CGRect
    let lastLineBounds: CGRect
    let visibleBounds: CGRect
    let metadataFrame: CGRect
    let metadataIsInline: Bool
    let codeBlocks: [MessageCodeGeometry]
    let fold: MessageTextFold?
}

/// The engine measures row geometry; selectable native text views install that geometry
/// to reproduce its line breaks. Metadata is drawn outside the text storage.
final class MessageTextLayout {
    let storage = NSTextStorage()
    let layoutManager = MessageMentionLayoutManager()
    let textContainer = NSTextContainer(size: .zero)
    private(set) var metadata: MessageMetadata?
    private(set) var assignedGeometry: MessageTextGeometry?
    private var cachedGeometry: MessageTextGeometry?
    private var cachedIdealSize: CGSize?
    private var cachedIdealWidth: CGFloat?
    private var codeAttachments:
        [(range: NSRange, attachment: MessageCodeAttachment, inset: CGFloat)] = []
    private var expanded: Bool?
    private var unwrappedCodeBlocks: Set<Int> = []

    init(
        attributedText: NSAttributedString = NSAttributedString(string: ""),
        metadata: MessageMetadata? = nil
    ) {
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        layoutManager.delegate = layoutManager
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        update(attributedText: attributedText, metadata: metadata)
    }

    @discardableResult
    func update(attributedText: NSAttributedString? = nil, metadata: MessageMetadata?) -> Bool {
        var textChanged = false
        if let attributedText, !storage.isEqual(to: attributedText) {
            storage.setAttributedString(attributedText)
            layoutManager.resetSpoilerParticles()
            codeAttachments.removeAll(keepingCapacity: true)
            storage.enumerateAttribute(
                .bubbleCodeBlock, in: NSRange(location: 0, length: storage.length)
            ) { value, range, _ in
                guard let attachment = value as? MessageCodeAttachment else { return }
                let paragraph =
                    self.storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
                    as? NSParagraphStyle
                self.codeAttachments.append(
                    (
                        range, attachment,
                        max(paragraph?.headIndent ?? 0, paragraph?.firstLineHeadIndent ?? 0)
                    ))
            }
            textChanged = true
        }
        let geometryChanged = textChanged || self.metadata?.size != metadata?.size
        if geometryChanged {
            cachedGeometry = nil
            cachedIdealSize = nil
            cachedIdealWidth = nil
        }
        self.metadata = metadata
        return geometryChanged
    }
    var assignedSize: CGSize { assignedGeometry?.size ?? .zero }

    /// Installs the engine's final geometry without measuring the visible text view.
    @discardableResult
    func install(geometry: MessageTextGeometry) -> Bool {
        let changed = assignedGeometry != geometry
        if changed || cachedGeometry?.containerWidth != geometry.containerWidth {
            for (block, attachment) in installedBlocks(geometry) {
                let fitted = attachment.fit(
                    width: block.frame.width, wraps: block.wraps,
                    measuredHeight: block.fullHeight)
                // A clipped attachment must not extend the native selection
                // rectangle through the fold button or beyond the row.
                if fitted || attachment.bounds.size != block.frame.size {
                    attachment.bounds.size = block.frame.size
                    layoutManager.invalidateLayout(
                        forCharacterRange: NSRange(location: block.characterIndex, length: 1),
                        actualCharacterRange: nil)
                }
            }
        }
        let containerSize = CGSize(width: geometry.containerWidth, height: .greatestFiniteMagnitude)
        if textContainer.size != containerSize {
            textContainer.size = containerSize
        }
        assignedGeometry = geometry
        cachedGeometry = geometry
        if changed {
            cachedIdealSize = nil
            cachedIdealWidth = nil
        }
        return changed
    }

    private var metadataGap: CGFloat {
        let font =
            storage.length > 0
            ? storage.attribute(.bubbleBodyFont, at: 0, effectiveRange: nil) as? BubbleNativeFont
                ?? storage.attribute(.font, at: 0, effectiveRange: nil) as? BubbleNativeFont : nil
        return ("0" as NSString).size(withAttributes: [
            .font: font ?? BubbleNativeFont.preferredFont(forTextStyle: .body)
        ]).width * 1.5
    }

    /// Bubble sizing needs only the intrinsic width. Do not lay out again at that
    /// width until a consumer actually needs the height or final glyph geometry.
    var idealWidth: CGFloat {
        if let cachedIdealWidth { return cachedIdealWidth }
        let geometry = geometry(for: 1_000_000)
        let width = max(
            geometry.bodyBounds.maxX + (metadata?.textTrailingOutset ?? 0),
            geometry.lastLineBounds.maxX + (storage.length > 0 && metadata != nil ? metadataGap : 0)
                + (metadata?.size.width ?? 0))
        let result = max(1, ceil(width))
        cachedIdealWidth = result
        return result
    }

    var idealSize: CGSize {
        if let cachedIdealSize { return cachedIdealSize }
        let size = geometry(for: idealWidth).size
        cachedIdealSize = size
        return size
    }

    func fittingSize(width: CGFloat?) -> CGSize {
        geometry(for: width ?? idealWidth).size
    }

    /// Concealed text remains in storage for stable layout, but is not a native
    /// selection/export target. Clamp at the nearest concealed run in the user's
    /// selection direction; ordinary text and independently selectable code retain
    /// native selection behavior. Hosts also apply this when a spoiler is hidden.
    func selectableRange(_ proposed: NSRange, previous: NSRange) -> NSRange {
        guard proposed.location != NSNotFound else { return proposed }
        let location = min(proposed.location, storage.length)
        var result = NSRange(
            location: location, length: min(proposed.length, storage.length - location))
        guard storage.length > 0 else { return result }
        storage.enumerateAttribute(.bubbleSpoiler, in: NSRange(location: 0, length: storage.length))
        { _, range, _ in
            guard layoutManager.isConcealed(at: range.location) else { return }
            if result.length == 0 {
                if result.location > range.location && result.location < NSMaxRange(range) {
                    let before = result.location - range.location
                    let after = NSMaxRange(range) - result.location
                    result.location = before <= after ? range.location : NSMaxRange(range)
                }
            } else if NSIntersectionRange(result, range).length > 0 {
                let end = NSMaxRange(result)
                if result.location >= range.location
                    || (previous.location != NSNotFound && previous.location >= NSMaxRange(range))
                {
                    result = NSRange(
                        location: NSMaxRange(range), length: max(0, end - NSMaxRange(range)))
                } else {
                    result.length = max(0, range.location - result.location)
                }
            }
        }
        return result
    }

    var accessibilityText: String {
        guard storage.length > 0 else { return "" }
        let text = storage.string as NSString
        var result = ""
        var previousHiddenIDs: [Int]?
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) {
            attributes, range, _ in
            if layoutManager.isConcealed(at: range.location) {
                let ids = attributes[.bubbleSpoiler] as? [Int]
                if ids != previousHiddenIDs { result += AppLanguage.localized("Spoiler") }
                previousHiddenIDs = ids
            } else {
                previousHiddenIDs = nil
                if let code = attributes[.bubbleCodeBlock] as? MessageCodeAttachment {
                    result += code.accessibilityCode
                } else {
                    result += text.substring(with: range)
                }
            }
        }
        return result
    }

    func configureDisplay(expanded: Bool?, unwrappedCodeBlocks: Set<Int>) {
        guard self.expanded != expanded || self.unwrappedCodeBlocks != unwrappedCodeBlocks else {
            return
        }
        self.expanded = expanded
        self.unwrappedCodeBlocks = unwrappedCodeBlocks
        cachedGeometry = nil
        cachedIdealSize = nil
        cachedIdealWidth = nil
    }

    private func fitCodeBlocks(width: CGFloat) {
        for (range, attachment, inset) in codeAttachments {
            guard
                attachment.fit(
                    width: width - inset,
                    wraps: !unwrappedCodeBlocks.contains(range.location))
            else { continue }
            layoutManager.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
        }
    }

    var codeBlocks: [(MessageCodeGeometry, MessageCodeAttachment)] {
        guard let geometry = assignedGeometry else { return [] }
        return installedBlocks(geometry)
    }

    private func installedBlocks(_ geometry: MessageTextGeometry)
        -> [(MessageCodeGeometry, MessageCodeAttachment)]
    {
        geometry.codeBlocks.compactMap { block in
            guard block.characterIndex < storage.length,
                let attachment = storage.attribute(
                    .bubbleCodeBlock, at: block.characterIndex, effectiveRange: nil)
                    as? MessageCodeAttachment
            else { return nil }
            return (block, attachment)
        }
    }

    func geometry(for proposedWidth: CGFloat) -> MessageTextGeometry {
        let width = proposedWidth.isFinite ? max(1, proposedWidth) : 1_000_000
        if let cachedGeometry, cachedGeometry.size.width == width { return cachedGeometry }
        // Only the footer extends into the right inset; body text keeps its own wrap width.
        let outset = min(metadata?.textTrailingOutset ?? 0, max(0, width - 1))
        let containerWidth = width - outset
        fitCodeBlocks(width: containerWidth)
        textContainer.size = CGSize(width: containerWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        var bodyBounds =
            storage.length == 0 ? CGRect.zero : layoutManager.usedRect(for: textContainer)
        var lastLine = CGRect.zero
        let glyphs = layoutManager.glyphRange(for: textContainer)
        // Native text views may extend used line fragments to the container edge
        // for selection. Those rectangles are not the intrinsic glyph width.
        let text = storage.string as NSString
        let font =
            expanded != nil && storage.length > 0
            ? storage.attribute(.bubbleBodyFont, at: 0, effectiveRange: nil) as? BubbleNativeFont
            : nil
        let lineHeight = ceil((font?.pointSize ?? 0) * 1.4)
        let limit = lineHeight * 30
        var visibleLength = storage.length
        var visibleHeight = limit
        var maximumGlyphX: CGFloat = 0
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, range, _ in
            if self.expanded == false, used.maxY > limit + 0.5, visibleLength == self.storage.length
            {
                visibleLength = self.layoutManager.characterIndexForGlyph(at: range.location)
                visibleHeight = used.minY
            }
            var inkRange = range
            while inkRange.length > 0 {
                let character = text.character(
                    at: self.layoutManager.characterIndexForGlyph(at: NSMaxRange(inkRange) - 1))
                guard
                    character == 10 || character == 13 || character == 0x2028 || character == 0x2029
                else { break }
                inkRange.length -= 1
            }
            let ink =
                inkRange.length > 0
                ? self.layoutManager.boundingRect(forGlyphRange: inkRange, in: self.textContainer)
                : .zero
            maximumGlyphX = max(maximumGlyphX, ink.maxX)
            lastLine = CGRect(
                x: used.minX, y: used.minY, width: max(0, ink.maxX - used.minX), height: used.height
            )
        }
        bodyBounds.size.width = maximumGlyphX
        if storage.string.last == "\n" || storage.string.last == "\r" {
            let extra = layoutManager.extraLineFragmentRect
            if extra.height > 0 {
                lastLine = CGRect(x: 0, y: extra.minY, width: 0, height: extra.height)
                bodyBounds.size.height = max(bodyBounds.maxY, extra.maxY) - bodyBounds.minY
            }
        }
        var codeBlocks: [MessageCodeGeometry] = []
        let foldable = lineHeight > 0 && bodyBounds.maxY > limit + 0.5
        let collapsed = foldable && expanded == false
        for (range, attachment, _) in codeAttachments {
            if collapsed && range.location > visibleLength { break }
            let glyph = layoutManager.glyphRange(
                forCharacterRange: range, actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyph, in: textContainer)
            var frame = CGRect(origin: rect.origin, size: attachment.bounds.size)
            if collapsed && frame.maxY > limit {
                // An attachment can span the cutoff. Keep its header and whole
                // visible code lines, not a blank gap or a second vertical scroller.
                let fixed = attachment.headerHeight + 2 * MessageCodeAttachment.verticalPadding
                let lines = floor((limit - frame.minY - fixed) / attachment.lineHeight)
                guard lines >= 1 else { break }
                frame.size.height = fixed + lines * attachment.lineHeight
                visibleLength = NSMaxRange(range)
                visibleHeight = frame.maxY
            }
            codeBlocks.append(
                MessageCodeGeometry(
                    characterIndex: range.location, frame: frame,
                    fullHeight: attachment.bounds.height, wraps: attachment.wraps))
        }
        var fold: MessageTextFold?
        if foldable, let expanded, let font {
            let bottom = expanded ? bodyBounds.maxY : visibleHeight
            #if os(iOS)
                let buttonHeight = max(44, lineHeight + 8)
            #else
                let buttonHeight = lineHeight + 8
            #endif
            let buttonWidth = ceil(font.pointSize * 7)
            let frame = CGRect(
                x: 0, y: ceil(bottom), width: min(buttonWidth, containerWidth), height: buttonHeight
            )
            fold = MessageTextFold(
                expanded: expanded, frame: frame,
                visibleLength: expanded ? nil : visibleLength)
            bodyBounds.size.width = max(bodyBounds.width, frame.width)
            bodyBounds.size.height = frame.maxY - bodyBounds.minY
            lastLine = frame
        }
        let naturalMetadata = metadata?.size ?? .zero
        let scale = naturalMetadata.width > 0 ? min(1, width / naturalMetadata.width) : 1
        let metadataSize = CGSize(
            width: naturalMetadata.width * scale, height: naturalMetadata.height * scale)
        let inline =
            metadata != nil && storage.length > 0
            && lastLine.maxX + metadataGap + metadataSize.width <= width
        let metadataY =
            inline
            ? max(
                lastLine.minY,
                lastLine.maxY - metadataSize.height + (metadata?.textBaselineDrop ?? 0))
            : ceil(bodyBounds.maxY)
        let metadataFrame =
            metadata == nil
            ? CGRect.zero
            : CGRect(
                x: width - metadataSize.width, y: metadataY, width: metadataSize.width,
                height: metadataSize.height)
        let glyphBounds =
            glyphs.length > 0 && bodyBounds.height <= lastLine.height + 0.5
            ? layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer) : bodyBounds
        let visibleBounds = metadata == nil ? glyphBounds : glyphBounds.union(metadataFrame)
        let result = MessageTextGeometry(
            size: CGSize(width: width, height: ceil(max(bodyBounds.maxY, metadataFrame.maxY))),
            containerWidth: containerWidth,
            bodyBounds: bodyBounds, lastLineBounds: lastLine, visibleBounds: visibleBounds,
            metadataFrame: metadataFrame, metadataIsInline: inline, codeBlocks: codeBlocks,
            fold: fold
        )
        cachedGeometry = result
        return result
    }

    /// TextKit's glyph rectangles include line leading. Core Text exposes the actual
    /// painted bounds, including fallback fonts and color emoji, relative to that baseline.
    func singleLineInkBounds() -> CGRect {
        layoutManager.ensureLayout(for: textContainer)
        let glyphs = layoutManager.glyphRange(for: textContainer)
        guard glyphs.length > 0 else { return .zero }
        let fragment = layoutManager.lineFragmentRect(
            forGlyphAt: glyphs.location, effectiveRange: nil)
        let location = layoutManager.location(forGlyphAt: glyphs.location)
        let line = CTLineCreateWithAttributedString(storage)
        let ink = CTLineGetImageBounds(line, nil)
        // Markdown can produce a whitespace-only run with no painted glyphs.
        guard !ink.isNull, !ink.isEmpty else {
            return layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        }
        return CGRect(
            x: fragment.minX + location.x + ink.minX,
            y: fragment.minY + location.y - ink.maxY,
            width: ink.width, height: ink.height)
    }
}

final class MessageMentionLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    var revealedSpoilers: Set<Int> = [] {
        didSet {
            if revealedSpoilers != oldValue { resetSpoilerParticles() }
        }
    }
    var particlePhase: CGFloat = 0
    private var spoilerFields: [Int: MessageSpoilerParticleField] = [:]

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldBreakLineByWordBeforeCharacterAt charIndex: Int
    ) -> Bool {
        guard let textStorage, charIndex > 0, charIndex < textStorage.length else { return true }
        // Treat a raw URL as one word: when it exceeds a line, TextKit falls
        // back to character wrapping instead of preferring URL punctuation.
        return
            !(textStorage.attribute(.bubbleRawURL, at: charIndex, effectiveRange: nil) != nil
            && textStorage.attribute(.bubbleRawURL, at: charIndex - 1, effectiveRange: nil) != nil)
    }

    func resetSpoilerParticles() { spoilerFields.removeAll(keepingCapacity: true) }

    func isConcealed(at index: Int) -> Bool {
        guard let textStorage, index >= 0, index < textStorage.length,
            let ids = textStorage.attribute(.bubbleSpoiler, at: index, effectiveRange: nil)
                as? [Int]
        else { return false }
        return ids.contains { !revealedSpoilers.contains($0) }
    }

    var hasConcealedSpoilers: Bool {
        guard let textStorage, textStorage.length > 0 else { return false }
        var hidden = false
        textStorage.enumerateAttribute(
            .bubbleSpoiler, in: NSRange(location: 0, length: textStorage.length)
        ) { _, range, stop in
            if self.isConcealed(at: range.location) {
                hidden = true
                stop.pointee = true
            }
        }
        return hidden
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        guard let textStorage else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        textStorage.enumerateAttribute(.bubbleSpoiler, in: characters) { _, range, _ in
            guard !self.isConcealed(at: range.location) else { return }
            let glyphs = NSIntersectionRange(
                glyphsToShow, self.glyphRange(forCharacterRange: range, actualCharacterRange: nil))
            if glyphs.length > 0 { super.drawGlyphs(forGlyphRange: glyphs, at: origin) }
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        // Drawing backgrounds a run at a time also suppresses inline-code colors
        // and mention pills beneath a concealed spoiler.
        guard let storage = textStorage else { return }
        let characterRange = self.characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        storage.enumerateAttribute(.bubbleSpoiler, in: characterRange) { _, range, _ in
            guard !self.isConcealed(at: range.location) else { return }
            let glyphs = NSIntersectionRange(
                glyphsToShow, self.glyphRange(forCharacterRange: range, actualCharacterRange: nil))
            if glyphs.length > 0 { super.drawBackground(forGlyphRange: glyphs, at: origin) }
        }
        guard let textStorage, let container = textContainers.first else { return }
        let characters = self.characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        textStorage.enumerateAttribute(.bubbleMentionTint, in: characters) { value, range, _ in
            guard let color = value as? BubbleNativeColor, !self.isConcealed(at: range.location)
            else { return }
            let glyphs = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            self.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, lineGlyphs, _ in
                let visibleGlyphs = NSIntersectionRange(glyphs, lineGlyphs)
                let visibleCharacters = self.characterRange(
                    forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
                let line = CTLineCreateWithAttributedString(
                    textStorage.attributedSubstring(from: visibleCharacters))
                let ink = CTLineGetImageBounds(line, nil)
                guard !ink.isNull, !ink.isEmpty else { return }
                let baseline = fragment.minY + self.location(forGlyphAt: visibleGlyphs.location).y
                // Selection rectangles include asymmetric line leading. Center the
                // pill on painted glyphs, including Chinese fallback fonts and emoji.
                self.enumerateEnclosingRects(
                    forGlyphRange: visibleGlyphs,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                    in: container
                ) { rect, _ in
                    color.setFill()
                    let background = CGRect(
                        x: rect.minX + origin.x, y: baseline - ink.maxY - 2 + origin.y,
                        width: rect.width, height: ink.height + 4)
                    #if os(macOS)
                        NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
                    #else
                        UIBezierPath(roundedRect: background, cornerRadius: 4).fill()
                    #endif
                }
            }
        }
        textStorage.enumerateAttribute(.bubbleSpoiler, in: characters) { _, range, _ in
            guard self.isConcealed(at: range.location) else { return }
            var fullRange = NSRange()
            _ = textStorage.attribute(
                .bubbleSpoiler, at: range.location,
                longestEffectiveRange: &fullRange,
                in: NSRange(location: 0, length: textStorage.length))
            let glyphs = self.glyphRange(forCharacterRange: fullRange, actualCharacterRange: nil)
            var rectangles: [CGRect] = []
            self.enumerateEnclosingRects(
                forGlyphRange: glyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
            ) { rect, _ in
                let mask = rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0, dy: 2)
                if mask.width > 0 && mask.height > 0 { rectangles.append(mask) }
            }
            let field: MessageSpoilerParticleField
            if let existing = self.spoilerFields[fullRange.location] {
                field = existing
            } else {
                field = MessageSpoilerParticleField()
                self.spoilerFields[fullRange.location] = field
            }
            let color =
                (textStorage.attribute(
                    .foregroundColor, at: fullRange.location,
                    effectiveRange: nil) as? BubbleNativeColor) ?? bubbleLabelColor
            field.draw(in: rectangles, color: color)
        }
    }
}

extension NSAttributedString.Key {
    static let bubbleURL = NSAttributedString.Key("ChahuaURL")
    static let bubbleRawURL = NSAttributedString.Key("ChahuaRawURL")
    static let bubbleBodyFont = NSAttributedString.Key("ChahuaBodyFont")
    static let bubbleMentionID = NSAttributedString.Key("ChahuaMentionID")
    static let bubbleMentionTint = NSAttributedString.Key("ChahuaMentionTint")
    static let bubbleSpoiler = NSAttributedString.Key("ChahuaSpoiler")
    static let bubbleCodeBlock = NSAttributedString.Key("ChahuaCodeBlock")
}
