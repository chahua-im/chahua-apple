import ChahuaAPI
import SwiftUI

enum StickerSearchTerms {
    private static func key(_ emoji: String) -> String {
        emoji.replacingOccurrences(of: "\u{fe0f}", with: "")
    }

    private static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        return scalars.contains { $0.properties.isEmoji && (!$0.isASCII || scalars.count > 1) }
    }

    static func limited(_ input: String, limitEmoji: Bool = true) -> String {
        var distinct = Set<String>()
        var count = 0
        for index in input.indices {
            let character = input[index]
            count += character.unicodeScalars.count
            if limitEmoji, isEmoji(character) { distinct.insert(key(String(character))) }
            if count > 255 || distinct.count > 64 { return String(input[..<index]) }
        }
        return input
    }

    static func keywords(_ query: String) -> [String] {
        guard query.contains(where: { $0.isLetter || $0.isNumber }),
            let catalog = try? ReactionEmojiCatalog.bundled.get()
        else { return [] }
        var terms = Set(query.filter { isEmoji($0) }.map { key(String($0)) })
        var additional: [String] = []
        let keyword = query.lowercased()
        for entry in catalog.search(query) {
            if terms.count >= 64 { break }
            if entry.keywords.contains(keyword), terms.insert(key(entry.emoji)).inserted {
                additional.append(entry.emoji)
            }
        }
        return additional
    }

    static func shortcuts(
        publicEmojis: [String], favorites: [MessageStickerResponse], recent: [String]
    ) -> [String] {
        let pool =
            publicEmojis.isEmpty
            ? favorites.flatMap { $0.emoji.filter { isEmoji($0) }.map(String.init) } : publicEmojis
        var byKey: [String: String] = [:]
        for emoji in pool { byKey[key(emoji)] = emoji }
        var picks: [String] = []
        for emoji in recent {
            if let match = byKey.removeValue(forKey: key(emoji)) { picks.append(match) }
            if picks.count == 4 { break }
        }
        let groups = ["😀😃😄😁😆😅😂🤣😹", "🥲😢😭😿", "😠😡🤬😤", "😍🥰😘😻", "😯😮😲😱"]
        func group(_ emoji: String) -> String { groups.first { $0.contains(emoji) } ?? emoji }
        var used = Set(picks.map(group))
        var deferred: [String] = []
        for emoji in pool {
            guard let match = byKey.removeValue(forKey: key(emoji)) else { continue }
            if used.insert(group(match)).inserted {
                picks.append(match)
            } else {
                deferred.append(match)
            }
            if picks.count == 12 { break }
        }
        picks.append(contentsOf: deferred.prefix(12 - picks.count))
        return picks
    }
}

struct StickerSearchView: View {
    @ObservedObject var library: StickerLibrary
    let onClose: () -> Void
    let tile: (MessageStickerResponse, String?) -> StickerPickerTile
    @State private var query = ""
    @State private var submitted: String?
    @State private var submission = 0
    @State private var results: [StickerSearchItem]?
    @State private var failed = false
    @State private var loading = false
    @State private var recent: [String] = []
    @FocusState private var focused: Bool
    @AppStorage(MessageReactionPreferences.recentStorageKey) private var recentEmoji = ""

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var history: GlobalSearchHistoryStore.Account? {
        guard let uid = library.accountID else { return nil }
        return library.searchHistory?.account(uid)
    }
    private struct Request: Equatable {
        let term: String?
        let revision: Int
        let submission: Int
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button("Back", systemImage: "chevron.backward", action: onClose)
                    .labelStyle(.iconOnly).keyboardShortcut(.cancelAction)
                    .frame(minWidth: 36, minHeight: 38)
                TextField("Search stickers by name or emoji", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .submitLabel(.search)
                    .onSubmit { submit(term) }
                    .onChange(of: query) { old, value in
                        let limited = StickerSearchTerms.limited(value)
                        if limited != value { query = limited }
                        if old.trimmingCharacters(in: .whitespacesAndNewlines)
                            != limited.trimmingCharacters(in: .whitespacesAndNewlines),
                            submitted != limited
                        {
                            submitted = nil
                            results = nil
                            loading = false
                            failed = false
                        }
                    }
                if !query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") {
                        query = ""
                        focused = true
                    }
                    .labelStyle(.iconOnly)
                }
                Button("Search") { submit(term) }.disabled(term.isEmpty || loading)
            }
            .padding(.horizontal, 10)
            ScrollView {
                if term.isEmpty {
                    suggestions
                } else if failed {
                    VStack {
                        Text("Couldn’t search stickers. Please try again.")
                        Button("Retry") { submit(term) }
                    }.padding()
                } else if let results {
                    if results.isEmpty {
                        Text("No stickers found").foregroundStyle(.secondary).padding()
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 80), spacing: 4)], spacing: 4
                        ) {
                            ForEach(results) { item in tile(item.sticker, item.packId) }
                        }.padding(8)
                    }
                } else if loading {
                    StickerLoadingGrid().accessibilityLabel("Loading stickers…")
                }
            }
            .id(submitted)
        }
        .onAppear {
            recent = history?.queries ?? []
            focused = true
        }
        .onChange(of: library.favorites) { _, _ in
            results?.removeAll { $0.packId == nil && !library.isFavorite($0.sticker) }
        }
        .task { await library.refreshShortcuts() }
        .task(
            id: Request(term: submitted, revision: library.contentRevision, submission: submission)
        ) {
            guard let submitted else { return }
            // Never send a draft in response to a pack change. Clear old results
            // immediately since access to their source pack may have been revoked.
            results = nil
            failed = false
            loading = true
            do {
                let items = try await library.searchStickers(submitted)
                guard !Task.isCancelled, self.submitted == submitted else { return }
                results = items
                if recent.first != submitted {
                    recent.removeAll { $0 == submitted }
                    recent.insert(submitted, at: 0)
                    if recent.count > 8 { recent.removeLast() }
                    history?.replace(with: recent)
                }
            } catch {
                guard !Task.isCancelled, self.submitted == submitted else { return }
                failed = true
                self.submitted = nil
            }
            loading = false
        }
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 10) {
            let shortcuts = StickerSearchTerms.shortcuts(
                publicEmojis: library.shortcuts,
                favorites: library.favorites,
                recent: MessageReactionPreferences.recent(from: recentEmoji))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 42), spacing: 4)], spacing: 4) {
                if library.loadingShortcuts && shortcuts.isEmpty {
                    ForEach(0..<6) { _ in Circle().fill(.quaternary).frame(width: 42, height: 42) }
                }
                ForEach(shortcuts, id: \.self) { emoji in
                    Button {
                        submit(emoji)
                    } label: {
                        Text(verbatim: emoji).font(.title2).frame(width: 42, height: 42).background(
                            .quaternary, in: Circle())
                    }.buttonStyle(.plain)
                }
            }
            if !recent.isEmpty {
                HStack {
                    Text("Recent searches").font(.headline)
                    Spacer()
                    Button("Clear") {
                        recent = []
                        history?.replace(with: [])
                    }
                    .accessibilityLabel("Clear recent searches")
                }
                ForEach(recent, id: \.self) { term in
                    Button {
                        submit(term)
                    } label: {
                        Text(verbatim: term).lineLimit(1).frame(
                            maxWidth: .infinity, minHeight: 32, alignment: .leading
                        ).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }.padding(.horizontal, 12)
    }

    private func submit(_ value: String) {
        guard !value.isEmpty, !loading || submitted != value else { return }
        if query != value { query = value }
        loading = true
        submission += 1
        submitted = value
        focused = false
    }
}
