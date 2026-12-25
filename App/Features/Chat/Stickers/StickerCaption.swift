import ChahuaAPI
import SwiftUI

struct StickerCaption: Equatable {
    var emoji = ""
    var name = ""

    // Unlike CharacterSet.whitespacesAndNewlines, Unicode White_Space does not
    // strip U+200B. Invisible controls must be rejected, not silently removed.
    private static let whitespace = CharacterSet(charactersIn: "\u{9}"..."\u{D}")
        .union(
            CharacterSet(
                charactersIn: " \u{85}\u{A0}\u{1680}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")
        )
        .union(CharacterSet(charactersIn: "\u{2000}"..."\u{200A}"))
    // ICU script extensions include shared punctuation and phonetic marks that
    // would be missed by checking only the primary script or Unicode block.
    private static let forbidden = try! NSRegularExpression(
        pattern:
            #"[^ -~！-～\p{Unified_Ideograph}\p{scx=Hira}\p{scx=Kana}\p{scx=Hang}\p{scx=Bopo}]|\p{Default_Ignorable_Code_Point}"#
    )

    var trimmedName: String { name.trimmingCharacters(in: Self.whitespace) }
    var trimmedEmoji: String { emoji.trimmingCharacters(in: Self.whitespace) }
    var submittedName: String? { trimmedName.isEmpty ? nil : trimmedName }
    var submittedEmoji: String? { trimmedEmoji.isEmpty ? nil : trimmedEmoji }

    var weight: Int? {
        let text = trimmedName
        guard
            Self.forbidden.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil
        else { return nil }
        return text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
    }

    var validEmoji: Bool {
        let text = trimmedEmoji
        if text.isEmpty { return true }
        guard text.count <= StickerPreferences.maximumStickerEmojiCount,
            let catalog = try? ReactionEmojiCatalog.bundled.get()
        else { return false }
        return text.allSatisfy { catalog.entry(for: String($0)) != nil }
    }

    var canEdit: Bool { (weight ?? Int.max) <= 12 && validEmoji }
    var canCreate: Bool { canEdit && (submittedEmoji != nil || submittedName != nil) }
}

struct StickerCaptionFields: View {
    @Binding var caption: StickerCaption
    var editing = false
    private let choices = ["😀", "😍", "😂", "😮", "😢", "🎉", "🔥", "👍", "❤️", "👀"]

    var body: some View {
        Section("Sticker Details") {
            TextField("Emoji", text: $caption.emoji, prompt: Text("e.g. 😊"))
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 38), spacing: 8)], alignment: .leading,
                spacing: 8
            ) {
                ForEach(choices, id: \.self) { candidate in
                    Button(candidate) { caption.emoji = caption.trimmedEmoji + candidate }
                        .buttonStyle(.bordered)
                        .disabled(
                            caption.trimmedEmoji.count
                                >= StickerPreferences.maximumStickerEmojiCount
                        )
                        .accessibilityLabel("Choose \(candidate)")
                }
            }
            if !caption.validEmoji {
                Text("Enter up to four complete emoji.").foregroundStyle(.red)
            }
            HStack {
                TextField("Name (optional)", text: $caption.name)
                if let weight = caption.weight {
                    Text("\(weight)/\(12)").monospacedDigit().foregroundStyle(
                        weight > 12 ? Color.red : .secondary)
                }
            }
            if caption.weight == nil {
                Text(
                    "Use printable ASCII, Chinese, Japanese, Korean or Bopomofo characters. Enter emoji separately."
                ).foregroundStyle(.red)
            } else if let weight = caption.weight, weight > 12 {
                Text(
                    "Names can have up to 12 points. ASCII counts as one, other characters as two."
                ).foregroundStyle(.red)
            }
            if !editing {
                Text("Enter a name, one to four emoji, or both.").font(.caption).foregroundStyle(
                    .secondary)
            }
        }
    }
}

extension MessageStickerResponse {
    var stickerLabel: String {
        let caption = preview.caption
        return caption.isEmpty ? AppLanguage.localized("Sticker") : caption
    }
}
