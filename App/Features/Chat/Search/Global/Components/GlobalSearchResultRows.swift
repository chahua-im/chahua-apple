import SwiftUI

struct GlobalSearchChatRow: View {
    let chat: GlobalSearchChat
    let query: String
    let onActivate: () -> Void

    var body: some View {
        GlobalSearchRowButton(name: chat.name, onActivate: onActivate) {
            SearchMatchText(text: chat.name, query: query)
            switch chat.kind {
            case .group(let count):
                Text("Group · \(count) members")
                    .globalSearchMetadata()
            case .directMessage:
                Text("Direct message")
                    .globalSearchMetadata()
            }
        }
    }
}

struct GlobalSearchPersonRow: View {
    let person: GlobalSearchPerson
    let query: String
    let onActivate: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        let layout =
            dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            GlobalSearchRowButton(name: person.name, onActivate: onActivate) {
                SearchMatchText(text: person.name, query: query)
                HStack(spacing: 4) {
                    SearchMatchText(text: "@\(person.handle)", query: query)
                    Text(verbatim: "·").accessibilityHidden(true)
                    Text(relationship)
                }
                .globalSearchMetadata()
            }
            Button(action, action: onActivate)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(person.relationship == .requested)
        }
    }

    private var relationship: LocalizedStringKey {
        switch person.relationship {
        case .notFriend: LocalizedStringKey("Not a friend yet")
        case .requested: LocalizedStringKey("Request sent")
        case .friend: LocalizedStringKey("Friend")
        }
    }

    private var action: LocalizedStringKey {
        switch person.relationship {
        case .notFriend: LocalizedStringKey("Add")
        case .requested: LocalizedStringKey("Requested")
        case .friend: LocalizedStringKey("Message")
        }
    }
}

struct GlobalSearchThreadRow: View {
    let thread: GlobalSearchThread
    let query: String
    let onActivate: () -> Void

    var body: some View {
        GlobalSearchRowButton(name: thread.chat, author: thread.author, onActivate: onActivate) {
            SearchMatchText(text: thread.title, query: query)
            Text("Thread in \(thread.chat) · \(thread.replyCount) replies")
                .globalSearchMetadata()
        }
    }
}

struct GlobalSearchMessageRow: View {
    let message: GlobalSearchMessage
    let query: String
    let onActivate: () -> Void

    var body: some View {
        GlobalSearchRowButton(name: message.sender, diameter: 28, onActivate: onActivate) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    source.fixedSize()
                    Spacer(minLength: 0)
                    date.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    source
                    date
                }
            }
            .globalSearchMetadata()
            SearchMatchText(text: message.text, query: query)
        }
    }

    private var source: some View {
        Text(
            "\(Text(verbatim: message.sender).fontWeight(.semibold).foregroundStyle(.primary)) in \(message.chat)"
        )
    }

    private var date: some View {
        Text(message.date, format: .dateTime.month(.abbreviated).day())
    }
}

struct GlobalSearchInviteCard: View {
    let invite: GlobalSearchInvite
    let onActivate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlobalSearchRowButton(name: invite.group, onActivate: onActivate) {
                Text(verbatim: invite.group).font(.headline)
                Text("Group · \(invite.memberCount) members").globalSearchMetadata()
                Text("Invited by \(invite.inviter)").globalSearchMetadata()
            }
            Text(verbatim: invite.description)
            Button(action: onActivate) {
                Text("Join group")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.accentColor)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            Text("Invite expires \(invite.expiry, format: .dateTime.month(.abbreviated).day())")
                .globalSearchMetadata()
                .frame(maxWidth: .infinity)
        }
        .padding(14)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct GlobalSearchRowButton<Content: View>: View {
    let name: String
    var diameter: CGFloat = 38
    var author: String? = nil
    let onActivate: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        Button(action: onActivate) {
            HStack(alignment: .top, spacing: 10) {
                AvatarView(url: nil, displayName: name, diameter: diameter)
                    .overlay(alignment: .topTrailing) {
                        if let author {
                            AvatarView(url: nil, displayName: author, diameter: 17)
                                .offset(x: 3, y: -3)
                        }
                    }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3, content: content)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: CircularHeaderIcon.diameter, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension View {
    fileprivate func globalSearchMetadata() -> some View {
        font(.subheadline).foregroundStyle(.secondary)
    }
}
