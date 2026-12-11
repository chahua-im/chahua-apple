import ChahuaAPI
import Combine
import SwiftUI

typealias ComposerMemberSearch =
    @MainActor @Sendable (ListMembersQuery) async throws -> [MemberResponse]

/// Both editors use the same chat-scoped picker. Native input owns the caret,
/// mention identities, and IME; this surface only searches and selects candidates.
struct ComposerMentionSuggestions: View {
    @ObservedObject var input: ComposerInputState
    let wireText: String
    let isEnabled: Bool
    var canMentionEveryone = false
    nonisolated let search: ComposerMemberSearch?
    @StateObject private var suggestions = ComposerMentionSuggestionsModel()

    private var mentionedIDs: [Int32] {
        let source = wireText as NSString
        return Array(
            Set(
                MessageMentions.pattern.matches(
                    in: wireText, range: NSRange(location: 0, length: source.length)
                ).compactMap { Int32(source.substring(with: $0.range(at: 1))) })
        ).sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            if suggestions.query != nil {
                VStack(spacing: 0) {
                    if suggestions.offersEveryone || !suggestions.members.isEmpty {
                        ScrollViewReader { scroll in
                            ScrollView {
                                VStack(spacing: 0) {
                                    if suggestions.offersEveryone {
                                        everyoneRow.id(ComposerMentionTarget.everyone)
                                    }
                                    ForEach(suggestions.members) { member in
                                        memberRow(member).id(
                                            ComposerMentionTarget.member(member.uid))
                                    }
                                }
                            }
                            .frame(height: min(CGFloat(suggestions.candidateCount) * 48, 192))
                            .onChange(of: suggestions.selectedTarget) { _, target in
                                if let target { scroll.scrollTo(target) }
                            }
                        }
                    }
                    if suggestions.isLoading {
                        ProgressView("Searching members…")
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    } else if suggestions.failed {
                        HStack {
                            Text("Couldn’t load members.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Retry") { refresh(force: true) }
                                .modifier(ComposerSendFocus())
                        }
                        .padding(12)
                    } else if suggestions.candidateCount == 0 {
                        Text("No matching members")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .accessibilityLabel("Mention suggestions")
            }
        }
        .onAppear {
            input.onMentionKey = { [weak suggestions = suggestions, weak input = input] key in
                guard let input else { return false }
                return suggestions?.handle(key, input: input) ?? false
            }
            refresh()
        }
        .onChange(of: input.mentionQuery) { _, _ in refresh() }
        .onChange(of: isEnabled) { _, _ in refresh() }
        .onChange(of: canMentionEveryone) { _, _ in refresh() }
        .onDisappear {
            input.onMentionKey = nil
            suggestions.dismiss()
        }
        .task(id: mentionedIDs) {
            guard let search else { return }
            await suggestions.resolveNames(mentionedIDs, input: input, search: search)
        }
    }

    private func refresh(force: Bool = false) {
        suggestions.update(
            input.mentionQuery,
            search: search, input: input, enabled: isEnabled,
            canMentionEveryone: canMentionEveryone, force: force
        )
    }

    private func memberRow(_ member: MemberResponse) -> some View {
        let name = ComposerMentionSuggestionsModel.label(member)
        return row(.member(member.uid), label: name) {
            AvatarView(
                url: member.avatarUrl.flatMap(URL.init(string:)), displayName: name,
                diameter: 28
            )
        } title: {
            Text(verbatim: name).lineLimit(1)
        }
    }

    private var everyoneRow: some View {
        row(.everyone, label: MessageMentions.everyoneName) {
            Image(systemName: "person.2.fill")
                .foregroundStyle(ChahuaTheme.accent)
                .frame(width: 28, height: 28)
        } title: {
            Text("Everyone Mention").lineLimit(1)
        }
    }

    private func row<Icon: View, Title: View>(
        _ target: ComposerMentionTarget, label: String,
        @ViewBuilder icon: () -> Icon, @ViewBuilder title: () -> Title
    ) -> some View {
        let selected = suggestions.selectedTarget == target
        return Button {
            _ = suggestions.select(target, input: input)
        } label: {
            HStack(spacing: 10) {
                icon().accessibilityHidden(true)
                title()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 48)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.14) : .clear)
        }
        .buttonStyle(.plain)
        .modifier(ComposerSendFocus())
        .accessibilityLabel("Mention \(label)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
final class ComposerMentionSuggestionsModel: ObservableObject {
    @Published private(set) var query: ComposerMentionQuery?
    @Published private(set) var members: [MemberResponse] = []
    @Published private(set) var offersEveryone = false
    @Published private var explicitTarget: ComposerMentionTarget?
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    private var request: Task<Void, Never>?
    private var dismissedQuery: ComposerMentionQuery?
    private var knownNames: [Int32: String] = [:]
    private var resolvedIDs = Set<Int32>()

    var candidateCount: Int { members.count + (offersEveryone ? 1 : 0) }

    var selectedTarget: ComposerMentionTarget? {
        explicitTarget ?? members.first.map { .member($0.uid) }
    }

    static func label(_ member: MemberResponse) -> String {
        member.username.flatMap { $0.isEmpty ? nil : $0 } ?? "User \(member.uid)"
    }

    func update(
        _ next: ComposerMentionQuery?, search: ComposerMemberSearch?, input: ComposerInputState,
        enabled: Bool = true, canMentionEveryone: Bool = false, force: Bool = false
    ) {
        guard enabled else {
            clear()
            return
        }
        if next != dismissedQuery { dismissedQuery = nil }
        guard let next, next != dismissedQuery else {
            clear()
            return
        }
        let term = next.query.lowercased()
        let showEveryone =
            canMentionEveryone
            && (term == "all" || MessageMentions.everyoneName.lowercased().hasPrefix(term))
        if !force, query == next {
            if !showEveryone, explicitTarget == .everyone { explicitTarget = nil }
            if offersEveryone != showEveryone { offersEveryone = showEveryone }
            if !offersEveryone, search == nil { clear() }
            return
        }
        clear()
        guard showEveryone || search != nil else { return }
        query = next
        offersEveryone = showEveryone
        guard let search else { return }
        isLoading = true
        request = Task { [weak self, weak input] in
            do {
                try await Task.sleep(for: .milliseconds(250))
                let members = try await search(.init(q: next.query.isEmpty ? nil : next.query))
                guard !Task.isCancelled, let self, let input, self.query == next else { return }
                self.members = members
                self.isLoading = false
                self.remember(members, input: input)
            } catch {
                guard !Task.isCancelled, let self, self.query == next else { return }
                self.isLoading = false
                self.failed = true
            }
        }
    }

    func handle(_ key: ComposerMentionKey, input: ComposerInputState) -> Bool {
        guard query != nil, !input.isComposing else { return false }
        switch key {
        case .dismiss:
            dismiss()
            return true
        case .up, .down:
            guard candidateCount > 0 else { return false }
            let index: Int?
            switch selectedTarget {
            case .everyone: index = 0
            case .member(let uid):
                index = members.firstIndex { $0.uid == uid }.map { $0 + (offersEveryone ? 1 : 0) }
            case nil: index = nil
            }
            let next =
                key == .down
                ? ((index ?? -1) + 1) % candidateCount
                : ((index ?? 0) + candidateCount - 1) % candidateCount
            let memberIndex = next - (offersEveryone ? 1 : 0)
            explicitTarget = memberIndex < 0 ? .everyone : .member(members[memberIndex].uid)
            return true
        case .accept:
            guard let selectedTarget else {
                // The broadcast row is never the default, even if search is
                // still loading or returns no individual members.
                return offersEveryone
            }
            _ = select(selectedTarget, input: input)
            return true
        }
    }

    func select(_ target: ComposerMentionTarget, input: ComposerInputState) -> Bool {
        guard let query, !input.isComposing else { return false }
        let label: String
        switch target {
        case .everyone:
            guard offersEveryone else { return false }
            label = MessageMentions.everyoneName
        case .member(let uid):
            guard let member = members.first(where: { $0.uid == uid }) else { return false }
            label = Self.label(member)
        }
        guard input.insertMention(target, label: label, query: query) else { return false }
        dismiss()
        return true
    }

    func dismiss() {
        dismissedQuery = query
        clear()
    }

    private func clear() {
        request?.cancel()
        request = nil
        query = nil
        members = []
        offersEveryone = false
        explicitTarget = nil
        isLoading = false
        failed = false
    }

    private func remember(_ members: [MemberResponse], input: ComposerInputState) {
        for member in members {
            knownNames[member.uid] = Self.label(member)
            resolvedIDs.insert(member.uid)
        }
        input.setMentionNames(knownNames)
    }

    /// Drafts already persist stable UID tokens. Resolve only their display
    /// labels; an unavailable/departed member keeps the native @User N fallback.
    func resolveNames(_ ids: [Int32], input: ComposerInputState, search: ComposerMemberSearch) async
    {
        for uid in ids where !resolvedIDs.contains(uid) {
            do {
                // Submitted search includes exact UID, ordered by UID. Starting
                // immediately before it avoids collisions with numeric names.
                let members = try await search(
                    .init(
                        q: String(uid), mode: "submitted", limit: 1,
                        after: uid == .min ? nil : uid - 1
                    ))
                guard !Task.isCancelled else { return }
                resolvedIDs.insert(uid)
                remember(members.filter { $0.uid == uid }, input: input)
            } catch {
                if Task.isCancelled { return }
                // Resolution is presentation-only: never replace or lose the UID.
            }
        }
    }
}
