import ChahuaAPI
import SwiftUI

extension InviteRequirement {
    var includesMedals: Bool {
        switch self {
        case .medals: true
        case .anyOf(let rules), .allOf(let rules): rules.contains(where: \.includesMedals)
        default: false
        }
    }
}

struct GroupInviteRules {
    var membership = false
    var group: SocialGroupSummary?
    var readAccess = false
    var minimum = 0
    var medals = false
    var medalIDs = Set<Int32>()
    var matchAny = false
    var approval = false
    var asksQuestion = false
    var question = ""

    var conditionCount: Int { (membership ? 1 : 0) + (readAccess ? 1 : 0) + (medals ? 1 : 0) }
    var isDirty: Bool { conditionCount > 0 || approval || !question.isEmpty }
    var approvalQuestion: String? {
        approval && asksQuestion ? question.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    var isValid: Bool {
        if membership && group == nil || medals && medalIDs.isEmpty { return false }
        if let approvalQuestion {
            return !approvalQuestion.isEmpty && approvalQuestion.unicodeScalars.count <= 100
                && !approvalQuestion.contains("\0")
        }
        return true
    }
    var directGroupID: String? {
        membership && (!matchAny || conditionCount == 1) ? group?.id : nil
    }
    var requirement: InviteRequirement? {
        var conditions: [InviteRequirement] = []
        if membership, let group { conditions.append(.chatMembership(chatId: group.id)) }
        if readAccess { conditions.append(.minimumReadAccess(minimum: minimum)) }
        if medals { conditions.append(.medals(medalIds: medalIDs.sorted())) }
        guard conditions.count > 1 else { return conditions.first }
        return matchAny ? .anyOf(rules: conditions) : .allOf(rules: conditions)
    }
}

struct GroupInviteMedalCatalog {
    let medals: [InviteMedal]
    let names: [Int32: String]

    init(_ medals: [InviteMedal]) {
        self.medals = medals
        names = Dictionary(uniqueKeysWithValues: medals.map { ($0.id, $0.name) })
    }
}

struct GroupInviteRulesEditor: View {
    let store: ChatStore
    let chatID: String
    @Binding var rules: GroupInviteRules
    @Binding var catalog: GroupInviteMedalCatalog?
    @State private var groups: [InviteReadAccessGroup]?
    @State private var groupsFailed = false
    @State private var showGroups = false
    @State private var retry = 0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DisclosureGroup("Requirements") {
            Toggle("Members of another group", isOn: $rules.membership)
            if rules.membership {
                NavigationLink {
                    GroupInviteGroupPicker(
                        store: store, title: "Prerequisite Group", excluding: chatID
                    ) {
                        rules.group = $0
                    }.voicePlaybackHeader()
                } label: {
                    if let group = rules.group {
                        Text(group.name)
                    } else {
                        Text("Choose prerequisite group")
                    }
                }
            }
            Toggle("Minimum reading access", isOn: $rules.readAccess)
            if rules.readAccess {
                Picker("Reading access", selection: $rules.minimum) {
                    ForEach(0...10, id: \.self) { Text(verbatim: String($0)).tag($0) }
                }
                DisclosureGroup("Eligible forum groups", isExpanded: $showGroups) {
                    if let groups {
                        let eligible = groups.filter { $0.readAccess >= rules.minimum }
                        if eligible.isEmpty { Text("No results found").foregroundStyle(.secondary) }
                        ForEach(eligible) { group in
                            let dark = group.chatGroupColorDark.flatMap { $0.isEmpty ? nil : $0 }
                            let color =
                                scheme == .dark
                                ? dark ?? group.chatGroupColor : group.chatGroupColor
                            LabeledContent {
                                Text(verbatim: String(group.readAccess))
                            } label: {
                                Text(group.name).foregroundStyle(
                                    color.flatMap { bubbleColor(hex: $0) } ?? .primary)
                            }
                        }
                    } else if groupsFailed {
                        Button("Retry") { retry += 1 }
                    } else {
                        ProgressView()
                    }
                }
                .task(id: showGroups ? retry : nil) {
                    guard showGroups, groups == nil else { return }
                    groupsFailed = false
                    do {
                        groups = try await store.inviteReadAccessGroups(chatID: chatID)
                    } catch is CancellationError {} catch { groupsFailed = true }
                }
            }
            Toggle("Hold any selected medal", isOn: $rules.medals)
            if rules.medals {
                NavigationLink {
                    InviteMedalPicker(
                        store: store, chatID: chatID, catalog: $catalog, selection: $rules.medalIDs
                    )
                    .voicePlaybackHeader()
                } label: {
                    Text("Choose medals")
                }
                if !rules.medalIDs.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(rules.medalIDs.sorted(), id: \.self) { id in
                                let name = catalog?.names[id] ?? String(id)
                                Button {
                                    rules.medalIDs.remove(id)
                                } label: {
                                    RoundChipLayout(isCircular: false) {
                                        HStack(spacing: 4) {
                                            Text(name)
                                            Image(systemName: "xmark")
                                        }.font(.caption)
                                            .padding(.horizontal, 8).padding(.vertical, 5)
                                    }.background(
                                        Color.accentColor.opacity(0.12),
                                        in: Capsule(style: .circular))
                                }.buttonStyle(.plain).accessibilityLabel("Remove \(name)")
                            }
                        }
                    }
                }
            }
            if rules.conditionCount > 1 {
                Picker("Match conditions", selection: $rules.matchAny) {
                    Text("All conditions").tag(false)
                    Text("Any condition").tag(true)
                }
            }
        }
        Toggle("Require administrator approval", isOn: $rules.approval)
        if rules.approval {
            Picker("Verification", selection: $rules.asksQuestion) {
                Text("Optional message").tag(false)
                Text("Required answer").tag(true)
            }
            if rules.asksQuestion {
                TextField("Question", text: $rules.question, axis: .vertical).lineLimit(1...5)
                Text("Up to 100 characters").font(.caption)
                    .foregroundStyle(
                        (rules.approvalQuestion?.unicodeScalars.count ?? 0) > 100
                            ? Color.red : Color.secondary)
            }
        }
    }
}

private struct InviteMedalPicker: View {
    let store: ChatStore
    let chatID: String
    @Binding var catalog: GroupInviteMedalCatalog?
    @Binding var selection: Set<Int32>
    @State private var query = ""
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        List {
            if let catalog {
                TextField("Search medals", text: $query)
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let matches =
                    term.isEmpty
                    ? catalog.medals
                    : catalog.medals.filter { $0.name.localizedCaseInsensitiveContains(term) }
                if matches.isEmpty { Text("No results found").foregroundStyle(.secondary) }
                ForEach(matches) { medal in
                    Toggle(
                        medal.name,
                        isOn: Binding(
                            get: { selection.contains(medal.id) },
                            set: { selected in
                                if selected {
                                    selection.insert(medal.id)
                                } else {
                                    selection.remove(medal.id)
                                }
                            }))
                }
            } else if failed {
                Button("Retry") { retry += 1 }
            } else {
                ProgressView()
            }
        }
        .modifier(GroupPanelNavigation(title: "Choose medals"))
        .task(id: retry) {
            guard catalog == nil else { return }
            failed = false
            do {
                catalog = GroupInviteMedalCatalog(try await store.inviteMedals(chatID: chatID))
            } catch is CancellationError {} catch { failed = true }
        }
    }
}

struct GroupInviteSummary: View {
    let invite: GroupInvite
    let medalNames: [Int32: String]
    var showsApproval = true

    var body: some View {
        if let uid = invite.targetUid {
            if let name = invite.targetName {
                LabeledContent("Recipient", value: name)
            } else {
                Text("Recipient: \(uid)")
            }
        } else if let requirement = invite.requirement {
            switch requirement {
            case .allOf(let rules):
                Text("All conditions").bold()
                ForEach(rules, id: \.self) { condition($0) }
            case .anyOf(let rules):
                Text("Any condition").bold()
                ForEach(rules, id: \.self) { condition($0) }
            default: condition(requirement)
            }
        } else {
            Text("Anyone with the link")
        }
        if showsApproval && invite.requiresApproval {
            Label("Administrator approval required", systemImage: "checkmark.shield")
            if let question = invite.approvalQuestion { Text(question) }
        }
    }

    @ViewBuilder private func condition(_ rule: InviteRequirement) -> some View {
        switch rule {
        case .chatMembership(let id):
            if case .anyOf = invite.requirement {
                LabeledContent("Members of another group", value: invite.requiredChatName ?? id)
            } else {
                Text("Required group: \(invite.requiredChatName ?? id)")
            }
        case .minimumReadAccess(let minimum):
            LabeledContent("Minimum reading access", value: String(minimum))
        case .medals(let ids):
            LabeledContent(
                "Hold any selected medal",
                value: ids.map { medalNames[$0] ?? String($0) }.formatted(.list(type: .or)))
        case .allOf, .anyOf: EmptyView()
        }
    }
}
