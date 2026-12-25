import ChahuaAPI
import Combine
import SwiftUI

typealias ComposerMemberSearch =
    @MainActor @Sendable (ListMembersQuery) async throws -> [MemberResponse]

/// Both editors use the same chat-scoped picker. Native input owns the caret,
/// mention identities, and IME; this surface only searches and selects candidates.
struct ComposerMentionSuggestions: View {
    @ObservedObject var input: ComposerInputState
    let isEnabled: Bool
    var canMentionEveryone = false
    var timeline: ConversationTimelineModel?
    var revision = 0
    var accountID: Int32?
    var replySenderID: Int32?
    nonisolated let search: ComposerMemberSearch?
    @StateObject private var suggestions = ComposerMentionSuggestionsModel()

    var body: some View {
        VStack(spacing: 0) {
            if suggestions.query != nil {
                VStack(spacing: 0) {
                    if suggestions.offersEveryone || !suggestions.displayedMembers.isEmpty {
                        ScrollViewReader { scroll in
                            ScrollView {
                                VStack(spacing: 0) {
                                    if suggestions.offersEveryone {
                                        everyoneRow.id(ComposerMentionTarget.everyone)
                                    }
                                    ForEach(suggestions.displayedMembers) { member in
                                        memberRow(member)
                                            .disabled(suggestions.members.isEmpty)
                                            .id(ComposerMentionTarget.member(member.uid))
                                    }
                                }
                            }
                            .frame(height: min(CGFloat(suggestions.displayedCount) * 48, 192))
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
                .accessibilityLabel(
                    timeline == nil
                        ? Text("Mention suggestions")
                        : Text("Mention suggestions, recent speakers first"))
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
        .onChange(of: revision) { _, _ in
            if input.mentionQuery != nil { refresh() }
        }
        .onChange(of: replySenderID) { _, _ in refresh() }
        .onDisappear {
            input.onMentionKey = nil
            suggestions.dismiss()
        }
    }

    private func refresh(force: Bool = false) {
        suggestions.update(
            input.mentionQuery,
            search: search, enabled: isEnabled,
            canMentionEveryone: canMentionEveryone, force: force,
            history: input.mentionQuery == nil ? .init() : timeline?.mentionHistory ?? .init(),
            accountID: timeline?.currentUserID ?? accountID, replySenderID: replySenderID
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
    @Published private var waitingMembers: [MemberResponse] = []
    @Published private(set) var offersEveryone = false
    @Published private var explicitTarget: ComposerMentionTarget?
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    private var request: Task<Void, Never>?
    private var dismissedQuery: ComposerMentionQuery?
    private var history = ComposerMentionHistory()
    private var recent: [MemberResponse] = []
    private var remote: [MemberResponse]?
    private var accountID: Int32?
    private var replySenderID: Int32?
    private var cache: [String: (time: ContinuousClock.Instant, members: [MemberResponse])] = [:]

    var candidateCount: Int { members.count + (offersEveryone ? 1 : 0) }
    // During an IME query change, keep the list mounted but never make a
    // result for an older prefix selectable by tap, Return or arrow keys.
    var displayedMembers: [MemberResponse] { members.isEmpty ? waitingMembers : members }
    var displayedCount: Int { displayedMembers.count + (offersEveryone ? 1 : 0) }

    var selectedTarget: ComposerMentionTarget? {
        explicitTarget ?? members.first.map { .member($0.uid) }
    }

    static func label(_ member: MemberResponse) -> String {
        MessageMentions.label(member.uid, name: member.username)
    }

    func update(
        _ next: ComposerMentionQuery?, search: ComposerMemberSearch?,
        enabled: Bool = true, canMentionEveryone: Bool = false, force: Bool = false,
        history: ComposerMentionHistory? = nil, accountID: Int32? = nil,
        replySenderID: Int32? = nil
    ) {
        if self.accountID != accountID {
            self.accountID = accountID
            cache.removeAll()
            clear()
        }
        guard enabled else {
            clear()
            return
        }
        if next != dismissedQuery { dismissedQuery = nil }
        guard let next, next != dismissedQuery else {
            clear()
            return
        }
        let history = history ?? ComposerMentionHistory()
        let term = next.query.lowercased()
        let showEveryone =
            canMentionEveryone
            && (term == "all" || MessageMentions.everyoneName.lowercased().hasPrefix(term))
        self.history = history
        self.replySenderID = replySenderID
        if !force, query == next {
            if !showEveryone, explicitTarget == .everyone { explicitTarget = nil }
            if offersEveryone != showEveryone { offersEveryone = showEveryone }
            refreshMembers()
            if !offersEveryone, search == nil, members.isEmpty { clear() }
            return
        }
        let previous = displayedMembers
        clear()
        recent = history.matching(term, excluding: accountID)
        guard showEveryone || search != nil || !recent.isEmpty else { return }
        query = next
        offersEveryone = showEveryone
        refreshMembers()
        guard let search, !term.isEmpty || members.count < ComposerMentionHistory.limit else {
            return
        }
        if !force, let cached = cache[next.query], cached.time.duration(to: .now) < .seconds(30) {
            remote = cached.members
            refreshMembers()
            return
        }
        if members.isEmpty {
            waitingMembers = previous.filter {
                !history.departed.contains($0.uid) && (!term.isEmpty || $0.uid != replySenderID)
            }
        }
        isLoading = true
        request = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
                let members = try await search(
                    .init(
                        q: next.query.isEmpty ? nil : next.query,
                        limit: ComposerMentionHistory.limit))
                guard !Task.isCancelled, let self, self.query == next else { return }
                self.cache[next.query] = (.now, members)
                if self.cache.count > 32,
                    let oldest = self.cache.min(by: { $0.value.time < $1.value.time })
                {
                    self.cache[oldest.key] = nil
                }
                self.remote = members
                self.waitingMembers = []
                self.refreshMembers()
                self.isLoading = false
            } catch {
                guard !Task.isCancelled, let self, self.query == next else { return }
                self.waitingMembers = []
                self.isLoading = false
                self.failed = true
            }
        }
    }

    private func refreshMembers() {
        guard let query else { return }
        if !waitingMembers.isEmpty {
            waitingMembers.removeAll {
                history.departed.contains($0.uid)
                    || (query.query.isEmpty && $0.uid == replySenderID)
            }
        }
        let candidates = history.candidates(
            recent: recent, remote: remote, hasKeyword: !query.query.isEmpty,
            accountID: accountID, replySenderID: replySenderID)
        if case .member(let uid) = explicitTarget, !candidates.contains(where: { $0.uid == uid }) {
            explicitTarget = nil
        }
        if members != candidates { members = candidates }
    }

    func handle(_ key: ComposerMentionKey, input: ComposerInputState) -> Bool {
        guard query != nil, !input.isComposing, !input.hasMarkedMentionInput else { return false }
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
                return offersEveryone || isLoading
            }
            _ = select(selectedTarget, input: input)
            return true
        }
    }

    func select(_ target: ComposerMentionTarget, input: ComposerInputState) -> Bool {
        guard let query else { return false }
        let label: String
        var hasName = true
        switch target {
        case .everyone:
            guard offersEveryone else { return false }
            label = MessageMentions.everyoneName
        case .member(let uid):
            guard let member = members.first(where: { $0.uid == uid }) else { return false }
            label = Self.label(member)
            hasName = member.username?.isEmpty == false
        }
        guard input.insertMention(target, label: label, query: query, hasName: hasName) else {
            return false
        }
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
        recent = []
        remote = nil
        members = []
        waitingMembers = []
        offersEveryone = false
        explicitTarget = nil
        isLoading = false
        failed = false
    }

}
