import ChahuaAPI
import SwiftUI

struct ForumProfileView: View {
    let details: ProfileDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status = details.forum?.customStatus, !status.isEmpty {
                Text(verbatim: status).font(.headline)
            }
            if let signature = details.forum?.signature, !signature.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Forum signature").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: signature).textSelection(.enabled)
                }
            }
            if let medals = details.forum?.medals, !medals.isEmpty {
                DisclosureGroup {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 82))]) {
                        ForEach(medals) { medal in
                            VStack {
                                medalImage(medal)
                                Text(verbatim: medal.name).font(.caption)
                            }
                        }
                    }
                } label: {
                    HStack {
                        Text("Forum medals")
                        Spacer()
                        ForEach(medals.prefix(4)) { medal in medalImage(medal) }
                        Text(medals.count, format: .number).foregroundStyle(.secondary)
                    }
                }
            }
            if let date = details.forum?.registeredAt {
                LabeledContent("Forum registration") {
                    Text(date, format: .dateTime.year().month())
                }
            }
            if let membership = details.groupMembership {
                VStack(alignment: .leading) {
                    Text(verbatim: membership.name).font(.headline)
                    LabeledContent("Joined on") {
                        Text(membership.joinedAt, style: .date)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.subheadline)
    }

    private func medalImage(_ medal: ProfileDetails.Medal) -> some View {
        AsyncImage(url: medal.imageUrl.flatMap(URL.init(string:))) { phase in
            if let image = phase.image {
                image.resizable().scaledToFit()
            } else {
                Image(systemName: "medal").foregroundStyle(.secondary)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityLabel(Text(verbatim: medal.name))
    }
}

struct CommonGroupsView: View {
    let store: ChatStore
    let uid: Int32
    let count: Int
    let open: (String) -> Void

    @State private var groups: [SocialGroupSummary] = []
    @State private var cursor: String?
    @State private var failed = false
    @State private var loading = false
    @State private var loaded = false
    @State private var expanded = false
    @State private var page = 0

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(groups) { group in
                    Button {
                        open(group.id)
                    } label: {
                        HStack {
                            AvatarView(
                                url: group.avatar.flatMap(URL.init(string:)),
                                displayName: group.name, diameter: 32)
                            Text(verbatim: group.name)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if loading {
                    ProgressView()
                } else if failed {
                    Text("Couldn’t load groups in common").foregroundStyle(.secondary)
                    Button("Retry") { page += 1 }
                } else if cursor != nil {
                    Button("Load more groups") { page += 1 }
                }
            }
            .padding(.top, 8)
        } label: {
            LabeledContent("Groups in common") { Text(count, format: .number) }
        }
        .task(id: expanded ? page : nil) {
            guard expanded, !loaded || cursor != nil else { return }
            loading = true
            defer { loading = false }
            do {
                let response = try await store.commonGroups(uid: uid, after: cursor)
                try Task.checkCancellation()
                var seen = Set(groups.map(\.id))
                groups.append(contentsOf: response.groups.filter { seen.insert($0.id).inserted })
                cursor = response.nextCursor == cursor ? nil : response.nextCursor
                failed = false
                loaded = true
            } catch is CancellationError {} catch {
                failed = true
            }
        }
    }
}
