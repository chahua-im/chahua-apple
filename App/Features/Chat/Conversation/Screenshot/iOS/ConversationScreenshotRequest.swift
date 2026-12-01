#if os(iOS)
    import ChahuaAPI
    import UIKit

    struct ConversationScreenshotRequest: Identifiable {
        let id = UUID()
        let messages: [MessageResponse]
        let chat: ChatListItem
        let threadID: String?
        let threadRoot: MessagePreview?
        let title: String
        let currentUserID: Int32
        let isDark: Bool
        let showAllAvatars: Bool
        let showsMessageDetails: Bool
        let language: String
        let locale: Locale
        let timeZone: TimeZone
        var readMessageIDs: Set<MessageID> = []
        var gapsBeforeMessages: [MessageID: ConversationScreenshotGap] = [:]

        var messageCountText: String {
            if messages.count == 1 { return localized("1 message") }
            return String(
                format: localized("%lld messages"), locale: locale, Int64(messages.count))
        }

        var dateRangeText: String {
            guard let firstMessage = messages.first else { return "" }
            var first = firstMessage.createdAt
            var last = first
            for message in messages.dropFirst() {
                first = min(first, message.createdAt)
                last = max(last, message.createdAt)
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            calendar.timeZone = timeZone
            if calendar.isDate(first, inSameDayAs: last) {
                let formatter = DateFormatter()
                formatter.locale = locale
                formatter.calendar = calendar
                formatter.timeZone = timeZone
                formatter.setLocalizedDateFormatFromTemplate("MMM d, yyyy")
                return formatter.string(from: first)
            }
            let formatter = DateIntervalFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = timeZone
            formatter.dateTemplate = "MMM d, yyyy"
            return formatter.string(from: first, to: last)
        }

        var transcriptSummary: String {
            let range = dateRangeText
            return range.isEmpty ? messageCountText : range + " · " + messageCountText
        }

        func localized(_ key: String.LocalizationValue) -> String {
            let captured = AppLanguage(rawValue: language) ?? .system
            let resolved: AppLanguage
            if captured == .system {
                let preferred = Bundle.preferredLocalizations(
                    from: ["en", "zh-Hans", "zh-Hant"], forPreferences: [locale.identifier])
                resolved = preferred.first.flatMap(AppLanguage.init(rawValue:)) ?? .english
            } else {
                resolved = captured
            }
            return AppLanguage.localized(key, language: resolved)
        }
    }

    enum ConversationScreenshotGap: Equatable {
        case known(Int)
        case unknown

        /// Only the supplied contiguous slice can establish an exact omission count.
        /// Snowflake distances do not represent message counts.
        static func between(selected: [MessageResponse], loaded: [MessageResponse])
            -> [MessageID: ConversationScreenshotGap]
        {
            let selectedIDs = Set(selected.lazy.map(\.id)).sorted()
            guard selectedIDs.count > 1 else { return [:] }
            let loadedSet = Set(loaded.lazy.map(\.id))
            let loadedIDs = loadedSet.sorted()
            var cursor = loadedIDs.startIndex
            var gaps: [MessageID: ConversationScreenshotGap] = [:]
            for index in selectedIDs.indices.dropFirst() {
                let previous = selectedIDs[index - 1]
                let next = selectedIDs[index]
                while cursor < loadedIDs.endIndex && loadedIDs[cursor] <= previous {
                    cursor += 1
                }
                let start = cursor
                while cursor < loadedIDs.endIndex && loadedIDs[cursor] < next {
                    cursor += 1
                }
                let omittedCount = cursor - start
                guard omittedCount > 0 else { continue }
                gaps[next] =
                    loadedSet.contains(previous) && loadedSet.contains(next)
                    ? .known(omittedCount) : .unknown
            }
            return gaps
        }

        func label(for request: ConversationScreenshotRequest) -> String {
            switch self {
            case .known(let count):
                if count == 1 { return request.localized("1 message not included") }
                return String(
                    format: request.localized("%lld messages not included"),
                    locale: request.locale, Int64(count))
            case .unknown:
                return request.localized("Messages not included")
            }
        }
    }

    /// The preview owns this directory. No decoded capture is retained here.
    struct ConversationScreenshotResult {
        let fileURL: URL
        let pixelSize: CGSize

        func removeTemporaryFile() {
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
    }

    enum ConversationScreenshotError: LocalizedError {
        case emptySelection
        case oversized
        case renderingFailed
        case savingFailed

        var errorDescription: String? {
            switch self {
            case .emptySelection:
                AppLanguage.localized("Select at least one message to export.")
            case .oversized:
                AppLanguage.localized("This screenshot is too tall. Select fewer messages.")
            case .renderingFailed:
                AppLanguage.localized("Unable to create the screenshot.")
            case .savingFailed:
                AppLanguage.localized("Unable to save the screenshot.")
            }
        }
    }
#endif
