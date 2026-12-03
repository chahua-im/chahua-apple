import ChahuaAPI
import SwiftUI

/// Forwarding surfaces keep their own immutable rows: no live timeline registration,
/// pending sends, read tracking, composer state, or conversation navigation.
struct ForwardReadOnlyTimeline: View {
    private let rows: [TimelineRow]
    let currentUserID: Int32
    var isThreadTimeline = false
    var alignsToBottom = false
    var openForwardedMessages: ((MessageResponse) -> Void)?

    init(
        messages: [MessageResponse], currentUserID: Int32, isThreadTimeline: Bool = false,
        alignsToBottom: Bool = false, redactedReplyIDs: Set<MessageID> = [],
        openForwardedMessages: ((MessageResponse) -> Void)? = nil
    ) {
        self.currentUserID = currentUserID
        self.isThreadTimeline = isThreadTimeline
        self.alignsToBottom = alignsToBottom
        self.openForwardedMessages = openForwardedMessages
        rows = TimelineRowsBuilder(
            currentUserID: currentUserID, calendar: .autoupdatingCurrent,
            capturedReplyRedactedIDs: redactedReplyIDs
        ).build(messages.sorted { $0.id < $1.id })
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        ForwardReadOnlyRow(
                            row: row, width: geometry.size.width, currentUserID: currentUserID,
                            isThreadTimeline: isThreadTimeline,
                            openForwardedMessages: openForwardedMessages)
                    }
                }
                .padding(.vertical, ChahuaTheme.Spacing.small)
                .frame(
                    minHeight: geometry.size.height,
                    alignment: alignsToBottom ? .bottom : .top)
            }
            .defaultScrollAnchor(alignsToBottom ? .bottom : .top)
        }
    }
}

/// The shared SwiftUI surface reuses the production native row boundary because
/// bubble text geometry, video posters, and animated media are implemented there.
/// Rebuilding those in SwiftUI would create a second, divergent bubble renderer.
struct ForwardReadOnlyRow: View {
    let row: TimelineRow
    let width: CGFloat
    let currentUserID: Int32
    let isThreadTimeline: Bool
    var showsMessageDetails = true
    var openForwardedMessages: ((MessageResponse) -> Void)?
    @Environment(\.mediaContext) private var mediaContext
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.conversationDisplayValues) private var displayValues
    @AppStorage(MessageTextSizePreference.storageKey)
    private var messageTextSize = MessageTextSizePreference.defaultValue
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.system.rawValue
    @State private var cache: TimelineRowCache

    init(
        row: TimelineRow, width: CGFloat, currentUserID: Int32, isThreadTimeline: Bool = false,
        showsMessageDetails: Bool = true,
        openForwardedMessages: ((MessageResponse) -> Void)? = nil
    ) {
        self.row = row
        self.width = width
        self.currentUserID = currentUserID
        self.isThreadTimeline = isThreadTimeline
        self.showsMessageDetails = showsMessageDetails
        self.openForwardedMessages = openForwardedMessages
        _cache = State(
            initialValue: TimelineRowCache(
                currentUserID: currentUserID, isThreadTimeline: isThreadTimeline))
    }

    var body: some View {
        let _ = dynamicTypeSize
        let environment = layoutEnvironment
        let prepared = cache.prepared(row, environment: environment)
        TimelineRowRepresentable(
            presentation: prepared.presentation, layout: prepared.layout,
            context: .init(currentUserID: currentUserID, isThreadTimeline: isThreadTimeline),
            actions: actions, mediaContext: mediaContext
        )
        .frame(width: prepared.layout.size.width, height: prepared.layout.size.height)
    }

    private var actions: TimelineBubbleActions {
        var actions = TimelineBubbleActions()
        actions.interactionContext.isReadOnly = true
        actions.openForwardedMessages = openForwardedMessages
        // In particular, quotes retain their summary but have no jump callback.
        return actions
    }

    private var layoutEnvironment: TimelineLayoutEnvironment {
        #if os(macOS)
            let defaultBodySize = BubbleNativeFont.systemFontSize
            let defaultCaptionSize: CGFloat = 10
            let defaultCaption2Size: CGFloat = 10
        #else
            let defaultBodySize: CGFloat = 17
            let defaultCaptionSize: CGFloat = 12
            let defaultCaption2Size: CGFloat = 11
        #endif
        return .current(
            timelineWidth: max(1, width), displayScale: displayScale,
            bodySize: MessageTextSizePreference.scaledSize(
                messageTextSize,
                systemSize: BubbleNativeFont.preferredFont(forTextStyle: .body).pointSize,
                defaultSize: defaultBodySize),
            captionSize: MessageTextSizePreference.scaledSize(
                messageTextSize,
                systemSize: BubbleNativeFont.preferredFont(forTextStyle: .caption1).pointSize,
                defaultSize: defaultCaptionSize),
            caption2Size: MessageTextSizePreference.scaledSize(
                messageTextSize,
                systemSize: BubbleNativeFont.preferredFont(forTextStyle: .caption2).pointSize,
                defaultSize: defaultCaption2Size),
            locale: locale, timeZone: timeZone, layoutDirection: layoutDirection,
            language: appLanguage, showAllAvatars: displayValues.showAllAvatars,
            showsMessageDetails: showsMessageDetails)
    }
}

struct ForwardHistoryFailureView: View {
    let title: LocalizedStringKey
    var unavailable = false
    let retry: () -> Void

    var body: some View {
        VStack(spacing: ChahuaTheme.Spacing.small) {
            Image(systemName: unavailable ? "lock.doc" : "exclamationmark.triangle")
                .font(.largeTitle)
            Text(title).font(.headline)
            if unavailable {
                Text("These messages are no longer available or you don’t have access.")
                    .foregroundStyle(ChahuaTheme.secondaryText)
            } else {
                Text("Check your connection and try again.")
                    .foregroundStyle(ChahuaTheme.secondaryText)
                Button("Retry", action: retry)
            }
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static func isUnavailable(_ error: Error) -> Bool {
        guard let error = error as? APIError else { return false }
        switch error {
        case .unauthorized, .invalidToken: return true
        case .http(let status, _), .invalidResponse(let status):
            return status == 401 || status == 403 || status == 404 || status == 410
        default: return false
        }
    }
}
