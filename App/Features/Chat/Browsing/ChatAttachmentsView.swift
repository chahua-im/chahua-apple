import ChahuaAPI
import Kingfisher
import SwiftUI

#if os(iOS)
    import UIKit
#endif

extension ChatAttachmentResponse {
    // Forwarded copies can reuse the attachment ID in another message.
    fileprivate var rowID: String { "\(messageId):\(id)" }
}

/// Each mounted browser owns its cursor; media kinds never share a page.
struct ChatAttachmentsView: View {
    @ObservedObject var store: ChatStore
    let chatID: String
    let kind: ChatAttachmentKind
    let onOpenMessage: (MessageResponse) -> Void
    var threadID: String?
    var embedded = false
    var isActive = true
    @Environment(\.imageDetailPresenter) private var imagePresenter
    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var items: [ChatAttachmentResponse] = []
    @State private var cursor: MessageID?
    @State private var loaded = false
    @State private var loading = false
    @State private var failed = false
    @State private var locating: String?
    @State private var sourceError = false
    @State private var pageGeneration: UInt64 = 0
    @State private var reloadRequested = false

    private var title: String {
        switch kind {
        case .image: AppLanguage.localized("Images")
        case .video: AppLanguage.localized("Videos")
        case .other: AppLanguage.localized("Files")
        }
    }

    private var usesInfoDesign: Bool {
        #if os(macOS)
            embedded
        #else
            // iPad modal cards can have a compact size class but retain the info design.
            embedded
                && (horizontalSizeClass == .regular || UIDevice.current.userInterfaceIdiom == .pad)
        #endif
    }

    private var emptyTitle: LocalizedStringKey {
        switch kind {
        case .image: "No images yet"
        case .video: "No videos yet"
        case .other: "No files yet"
        }
    }

    private var emptySymbol: String {
        switch kind {
        case .image: "photo"
        case .video: "video"
        case .other: "doc"
        }
    }

    var body: some View {
        Group {
            if embedded {
                LazyVStack(alignment: .leading, spacing: 12) { rows }
            } else {
                if kind == .other {
                    List { rows }
                        .navigationTitle(title)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) { rows }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                    .navigationTitle(title)
                }
            }
        }
        .task { if isActive && !loaded { await load() } }
        .onChange(of: isActive) { _, active in
            // A section change must not cancel and restart an in-flight page.
            if active && !loaded { Task { await load() } }
        }
        .onReceive(store.conversationMessages.changes, perform: receiveChange)
        .alert("Couldn’t open source message", isPresented: $sourceError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The message may no longer be accessible. Your attachment list has been kept.")
        }
    }

    @ViewBuilder
    private var rows: some View {
        Group {
            if threadID == nil {
                Text("Attachments from the whole chat, including its threads.")
            } else {
                Text("Attachments from the original message and its replies.")
            }
        }
        .font(usesInfoDesign ? .caption : .footnote)
        .foregroundStyle(.secondary)
        if kind == .other {
            let months = Dictionary(grouping: items) { item in
                calendar.dateInterval(of: .month, for: item.messageCreatedAt)?.start
                    ?? item.messageCreatedAt
            }
            ForEach(months.keys.sorted(by: >), id: \.self) { month in
                Section {
                    ForEach(months[month] ?? [], id: \.rowID) { item in
                        fileRow(item)
                    }
                } header: {
                    Text(month, format: .dateTime.year().month(.wide))
                        .font(.headline)
                }
            }
        } else {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 3)],
                spacing: 3
            ) {
                ForEach(items, id: \.rowID) { item in
                    ChatAttachmentMediaTile(
                        item: item, isVideo: kind == .video, isActive: isActive,
                        isLocating: locating != nil,
                        onOpen: { Task { await openMedia(item) } },
                        onLocate: { Task { await locate(item) } }
                    )
                }
            }
        }
        if loading {
            ProgressView("Loading attachments…")
        } else if failed {
            Button("Couldn’t load attachments. Retry") { Task { await load() } }
        } else if loaded && items.isEmpty {
            if usesInfoDesign {
                VStack(spacing: 8) {
                    Image(systemName: emptySymbol)
                        .font(.system(size: 20, weight: .regular))
                        .accessibilityHidden(true)
                    Text(emptyTitle)
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .accessibilityElement(children: .combine)
            } else {
                Text("No attachments in this section").foregroundStyle(.secondary)
            }
        }
        if loaded && cursor != nil && !loading && !failed {
            Button("Load Older Attachments") { Task { await load() } }
        } else if loaded && cursor == nil && !items.isEmpty {
            Text("All attachments loaded").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func fileRow(_ item: ChatAttachmentResponse) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            MessageFileAttachmentView(
                url: URL(string: item.url), fileName: item.fileName,
                contentType: item.kind, byteCount: item.size)
            if item.kind.lowercased().hasPrefix("audio/"), let url = URL(string: item.url),
                ["https", "http"].contains(url.scheme?.lowercased() ?? "")
            {
                AudioFilePlayback(url: url, fileID: item.url, message: nil).id(url)
            }
            Text(
                "\(item.sender.name ?? "User \(item.sender.uid)") · \(item.size.formatted(.byteCount(style: .file)))"
            )
            .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(item.messageCreatedAt, style: .date).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Show Message") { Task { await locate(item) } }
                    .font(.caption).disabled(locating != nil)
            }
        }
        .padding(.vertical, embedded ? 12 : 4)
        .padding(.horizontal, embedded ? 16 : 0)
        .background {
            if embedded {
                RoundedRectangle(cornerRadius: 18)
                    .fill(ChahuaTheme.ChatBubble.incomingBackground(for: colorScheme))
            }
        }
    }

    private func load() async {
        guard isActive, !loading, !loaded || cursor != nil else { return }
        let requestGeneration = pageGeneration
        let snapshot = store.conversationMessages.beginSnapshot(chatID: chatID)
        reloadRequested = false
        loading = true
        failed = false
        defer {
            store.conversationMessages.endSnapshot(snapshot)
            loading = false
            // Invalidation while a page was in flight needs one fresh first page,
            // not a concurrent request for every invalidation notification.
            if reloadRequested, isActive, !loaded, !Task.isCancelled {
                Task { await load() }
            }
        }
        do {
            let page = try await store.chatAttachments(
                chatID: chatID, kind: kind, before: cursor, threadID: threadID)
            try Task.checkCancellation()
            guard requestGeneration == pageGeneration else { return }
            var known = Set(items.map(\.rowID))
            items.append(contentsOf: page.attachments.filter { known.insert($0.rowID).inserted })
            cursor = page.olderCursor
            loaded = true
            for event in store.conversationMessages.eventsDuringSnapshot(snapshot) {
                receiveAttachmentEvent(event)
            }
        } catch is CancellationError {
        } catch {
            if requestGeneration == pageGeneration { failed = true }
        }
    }

    private func receiveChange(_ change: ConversationChange) {
        switch change {
        case .realtime(let event):
            receiveAttachmentEvent(event)
        case .syncHistoryInvalidated(let changedChatID, _):
            guard changedChatID == chatID else { return }
            pageGeneration &+= 1
            reloadRequested = true
            items = []
            cursor = nil
            loaded = false
            failed = false
            if isActive, !loading { Task { await load() } }
        case .reset:
            pageGeneration &+= 1
            reloadRequested = false
            items = []
            cursor = nil
            loaded = false
            failed = false
        default:
            break
        }
    }

    private func receiveAttachmentEvent(_ event: RealtimeServerEvent) {
        switch event {
        case .message(let message), .messageUpdated(let message):
            guard message.chatId == chatID else { return }
            let availableIDs = Set(
                message.attachments.lazy.filter { $0.state == .available }.map(\.id))
            items.removeAll {
                $0.messageId == message.id && (message.isDeleted || !availableIDs.contains($0.id))
            }
        case .messageDeleted(let message):
            guard message.chatId == chatID else { return }
            items.removeAll { $0.messageId == message.id }
        case .messagesBulkDeleted(let payload):
            guard payload.chatId == chatID else { return }
            let deletedIDs = Set(payload.messageIds)
            items.removeAll { deletedIDs.contains($0.messageId) }
        default:
            break
        }
    }

    private func openMedia(_ item: ChatAttachmentResponse) async {
        guard locating == nil else { return }
        let selectionGeneration = pageGeneration
        locating = item.id
        defer { locating = nil }
        do {
            // The listing is an available-only projection, but a retained tile can
            // outlive deletion of its media. Revalidate only this live selection.
            let message = try await store.forwardSourceMessage(
                chatID: chatID, messageID: item.messageId)
            try Task.checkCancellation()
            guard selectionGeneration == pageGeneration,
                items.contains(where: { $0.rowID == item.rowID })
            else { return }
            guard !message.isDeleted,
                let attachment = message.attachments.first(where: { $0.id == item.id }),
                attachment.state == .available
            else {
                items.removeAll { $0.rowID == item.rowID }
                return
            }
            let media = message.attachments.filter { $0.state == .available }.map { sibling in
                MessageImageItem(
                    id: sibling.id, url: URL(string: sibling.url),
                    contentType: sibling.kind, fileName: sibling.fileName,
                    width: sibling.width.map(Int.init), height: sibling.height.map(Int.init))
            }
            guard
                var gallery = MessageImageGallery(
                    messageID: message.id.description, items: media, selectedID: attachment.id,
                    sentAt: message.createdAt)
            else { return }
            gallery.liveChatID = chatID
            imagePresenter?.present(gallery)
        } catch is CancellationError {
        } catch { sourceError = true }
    }

    private func locate(_ item: ChatAttachmentResponse) async {
        guard locating == nil else { return }
        locating = item.id
        defer { locating = nil }
        do {
            let message = try await store.forwardSourceMessage(
                chatID: chatID, messageID: item.messageId)
            try Task.checkCancellation()
            guard !message.isDeleted, items.contains(where: { $0.rowID == item.rowID }) else {
                sourceError = true
                return
            }
            onOpenMessage(message)
        } catch is CancellationError {
        } catch { sourceError = true }
    }
}

private struct ChatAttachmentMediaTile: View {
    let item: ChatAttachmentResponse
    let isVideo: Bool
    let isActive: Bool
    let isLocating: Bool
    let onOpen: () -> Void
    let onLocate: () -> Void
    @State private var thumbnailFailed = false
    @State private var thumbnailAttempt = 0

    // A stable pixel budget also keeps cache entries reusable across layout changes.
    private let thumbnailPixelSize = CGSize(width: 512, height: 512)

    var body: some View {
        Button(action: onOpen) {
            GeometryReader { geometry in
                ZStack {
                    Color.secondary.opacity(0.12)
                    if isActive {
                        thumbnail
                            .id(thumbnailAttempt)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                    if isVideo {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.fileName).lineLimit(2).truncationMode(.middle)
                            Text(item.size, format: .byteCount(style: .file))
                        }
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.black.opacity(0.55))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        Image(systemName: "play.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.black.opacity(0.55), in: Circle())
                            .frame(
                                maxWidth: .infinity, maxHeight: .infinity,
                                alignment: .topTrailing
                            )
                            .padding(8)
                    }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Locate Message", systemImage: "text.bubble", action: onLocate)
                .disabled(isLocating)
            if thumbnailFailed {
                Button("Retry Thumbnail", systemImage: "arrow.clockwise") {
                    thumbnailFailed = false
                    thumbnailAttempt += 1
                }
            }
        }
        .accessibilityLabel(
            (isVideo ? Text("Video") : Text("Image")) + Text(verbatim: ": \(item.fileName)")
        )
        .accessibilityValue(
            thumbnailFailed
                ? Text("Thumbnail unavailable")
                : Text(item.messageCreatedAt, style: .date)
        )
        .accessibilityActions {
            Button("Locate Message") {
                if !isLocating { onLocate() }
            }
            if thumbnailFailed {
                Button("Retry Thumbnail") {
                    thumbnailFailed = false
                    thumbnailAttempt += 1
                }
            }
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        if URL(string: item.url) == nil {
            thumbnailContent(.failure)
        } else if isVideo {
            ChatAttachmentVideoThumbnail(
                url: URL(string: item.url), pixelSize: thumbnailPixelSize,
                content: thumbnailContent)
        } else {
            CachedImageView(
                url: URL(string: item.url), thumbnailPixelSize: thumbnailPixelSize,
                content: thumbnailContent)
        }
    }

    @ViewBuilder
    private func thumbnailContent(_ phase: RemoteImagePhase) -> some View {
        switch phase {
        case .empty:
            ProgressView()
        case .success(let image):
            image.resizable().scaledToFill()
                .onAppear { thumbnailFailed = false }
        case .failure:
            VStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                Text("Thumbnail unavailable").font(.caption)
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(8)
            .onAppear { thumbnailFailed = true }
        }
    }
}

/// Kingfisher stores the generated JPEG in the account's existing image cache;
/// AVFoundation handles remote extraction without another video download/cache layer.
private struct ChatAttachmentVideoThumbnail<Content: View>: View {
    let url: URL?
    let pixelSize: CGSize
    @ViewBuilder var content: (RemoteImagePhase) -> Content
    @Environment(\.mediaContext) private var mediaContext

    var body: some View {
        if let url, let mediaContext {
            MediaPolicyView(context: mediaContext) { policy in
                let key = Request(
                    url: url, context: ObjectIdentifier(mediaContext),
                    cacheOnly: !policy.allowsNetwork())
                Poster(
                    request: key, pixelSize: pixelSize, cache: mediaContext.cache, content: content
                )
                .id(key)
            }
        } else {
            content(.failure)
        }
    }

    private struct Request: Hashable {
        let url: URL
        let context: ObjectIdentifier
        let cacheOnly: Bool
    }

    private struct Poster: View {
        let request: Request
        let pixelSize: CGSize
        let cache: ImageCache
        let content: (RemoteImagePhase) -> Content
        @State private var provider: VideoPoster?

        var body: some View {
            Group {
                if let provider {
                    KFImage.dataProvider(provider)
                        .setProcessor(DownsamplingImageProcessor(size: pixelSize))
                        .scaleFactor(1)
                        .targetCache(cache)
                        .cacheOriginalImage()
                        .onlyFromCache(request.cacheOnly)
                        .cancelOnDisappear(true)
                        .placeholder { content(request.cacheOnly ? .failure : .empty) }
                        .onFailureView { content(.failure) }
                        .contentConfigure { image, isLoaded in
                            if isLoaded { content(.success(image)) }
                        }
                } else {
                    content(request.cacheOnly ? .failure : .empty)
                }
            }
            .task { provider = VideoPoster(url: request.url) }
            .onDisappear {
                // Cancel queued starts as well as frame generation already in flight.
                provider?.cancel()
                provider = nil
            }
        }
    }
}
