import ChahuaAPI
import SwiftUI
import UserNotifications

enum SettingsPage: String, Identifiable {
    case language, appearance, conversations, presencePrivacy, readReceiptPrivacy, storage,
        diagnostics, reactions,
        stickerPacks, notifications, friendRequestPermission, blockedUsers, savedMessages

    static let generalPages: [Self] = [
        .language, .appearance, .conversations, .storage,
    ]
    static let stickerPages: [Self] = [.reactions, .stickerPacks]
    static let privacyPages: [Self] = [
        .presencePrivacy, .readReceiptPrivacy, .friendRequestPermission, .blockedUsers,
    ]
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .language: "Language"
        case .appearance: "Appearance"
        case .conversations: "Conversations"
        case .presencePrivacy: "Last Seen & Online"
        case .readReceiptPrivacy: "Read Receipts"
        case .storage: "Storage"
        case .diagnostics: "Diagnostics"
        case .reactions: "Quick Reaction"
        case .stickerPacks: "Manage Sticker Packs"
        case .notifications: "Push Notifications"
        case .friendRequestPermission: "Friend Request Permission"
        case .blockedUsers: "Blocked Users"
        case .savedMessages: "Saved Messages"
        }
    }

    var symbol: String {
        switch self {
        case .language: "globe"
        case .appearance: "paintpalette"
        case .conversations: "bubble.left.and.bubble.right"
        case .presencePrivacy: "eye"
        case .readReceiptPrivacy: "checkmark.message"
        case .storage: "internaldrive"
        case .diagnostics: "waveform.path.ecg"
        case .reactions: "face.smiling"
        case .stickerPacks: "square.stack"
        case .notifications: "bell"
        case .friendRequestPermission: "person.badge.shield.checkmark"
        case .blockedUsers: "hand.raised.slash"
        case .savedMessages: "bookmark"
        }
    }

    var iconColor: Color {
        switch self {
        case .savedMessages, .language: .blue
        case .appearance, .friendRequestPermission: .purple
        case .conversations: .green
        case .storage, .diagnostics: .gray
        case .presencePrivacy: .cyan
        case .readReceiptPrivacy, .reactions: .orange
        case .blockedUsers: .red
        case .stickerPacks: .pink
        case .notifications: .red
        }
    }
}

struct SettingsPageLabel: View {
    let page: SettingsPage

    var body: some View {
        Label {
            Text(page.title)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: page.symbol)
                .resizable()
                .scaledToFit()
                .symbolVariant(.fill)
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .frame(width: 28, height: 28)
                .background(
                    page.iconColor,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .accessibilityHidden(true)
        }
    }
}

struct NotificationSettingsView: View {
    @ObservedObject var notifications: PushNotificationCoordinator
    @ObservedObject var chatStore: ChatStore
    let me: MeResponse
    let isSigningOut: Bool
    let onSignOut: () -> Void
    var onOpenChat: (ChatListItem) -> Void = { _ in }
    let onOpenSource: (MessageResponse, ChatListItem) -> Void
    var usesHeroLayout = false
    var onClose: (() -> Void)? = nil
    @State private var profileUserID: Int32?
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system.rawValue
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system.rawValue
    @Environment(\.conversationDisplayValues) private var displayValues
    @AppStorage(MessageTextSizePreference.storageKey)
    private var messageTextSize = MessageTextSizePreference.defaultValue
    @AppStorage(ConversationListPreferences.unreadBadgeColorStorageKey)
    private var unreadBadgeColor = ConversationUnreadBadgeColor.default.rawValue
    @Environment(\.mediaContext) private var mediaContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            #if os(macOS)
                MacSettingsNavigationView(settings: self)
            #else
                IOSSettingsNavigationView(settings: self)
            #endif
        }
        .voicePlaybackCovered(profileUserID != nil)
        .appAppearance()
        .task { await notifications.refreshAuthorization() }
        .sheet(
            isPresented: Binding(
                get: { profileUserID != nil },
                set: { if !$0 { profileUserID = nil } })
        ) {
            NavigationStack {
                if let uid = profileUserID {
                    UserProfileView(
                        uid: uid, currentUserID: me.uid, store: chatStore,
                        onClose: { profileUserID = nil },
                        onOpenChat: { chat in
                            profileUserID = nil
                            onOpenChat(chat)
                        }
                    )
                    .voicePlaybackHeader()
                }
            }
            .voicePlaybackCover { profileUserID = nil }
            .modifier(ProfileModalSizing())
        }
        .environment(\.locale, (AppLanguage(rawValue: language) ?? .system).locale)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await notifications.refreshAuthorization() }
            }
        }
    }

    var appVersionFooter: some View {
        Text(verbatim: "\(AppConfiguration.version.number) (\(AppConfiguration.version.build))")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("settings-app-version")
    }

    @ViewBuilder
    func accountSummary(transitionTarget: Bool = true) -> some View {
        if usesHeroLayout {
            VStack(spacing: 14) {
                let avatar = AvatarView(
                    url: me.avatarUrl.flatMap(URL.init(string:)),
                    displayName: me.username,
                    diameter: 112
                )
                .overlay {
                    Circle().strokeBorder(.white, lineWidth: 4)
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.10),
                    radius: 16, y: 12
                )
                #if os(iOS)
                    if transitionTarget {
                        avatar.modifier(AccountAvatarEndpoint(role: .hero))
                    } else {
                        avatar
                    }
                #else
                    avatar
                #endif
                Text(me.username)
                    .font(.system(size: 28, weight: .bold))
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 24)
            .accessibilityElement(children: .combine)
        } else {
            VStack(spacing: 12) {
                AvatarView(
                    url: me.avatarUrl.flatMap(URL.init(string:)),
                    displayName: me.username,
                    diameter: 88)
                Text(me.username)
                    .font(.title2.weight(.bold))
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .accessibilityElement(children: .combine)
        }
    }
    func sidebarAccountSummary(compact: Bool) -> some View {
        Button {
            profileUserID = me.uid
        } label: {
            HStack(spacing: 10) {
                AvatarView(
                    url: me.avatarUrl.flatMap(URL.init(string:)),
                    displayName: me.username, diameter: compact ? 44 : 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(me.username)
                        .font(.system(size: compact ? 15 : 18, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("View profile")
                        .font(.system(size: compact ? 12 : 14))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var signOutRow: some View {
        SettingsSignOutButton(
            accountID: me.uid,
            username: me.username,
            sessionRevision: chatStore.sessionRevision,
            isBusy: isSigningOut || notifications.isUnregistering,
            hasLocalWork: {
                chatStore.drafts.hasUnsavedWork || chatStore.outgoingQueue.hasSignOutWork
            },
            onSignOut: onSignOut
        )
    }

    var autoSortPacksRow: some View {
        StickerSortRow(library: chatStore.stickers, packs: true)
    }

    var autoSortFavoritesRow: some View {
        StickerSortRow(library: chatStore.stickers, packs: false)
    }

    var blockedUsersRow: some View {
        BlockedUsersSettingsLink(currentUserID: me.uid, store: chatStore)
    }

    @ViewBuilder
    func page(_ page: SettingsPage, grouped: Bool) -> some View {
        if page == .savedMessages {
            SavedMessagesView(store: chatStore, onOpenSource: onOpenSource)
                .voicePlaybackHeader()
        } else if page == .language {
            LanguageSettingsView(store: chatStore)
                .id("\(me.uid)-\(chatStore.sessionRevision)")
        } else if page == .friendRequestPermission {
            FriendVerificationSettingsView(store: chatStore, grouped: grouped)
                .id(ObjectIdentifier(chatStore))
        } else if page == .blockedUsers {
            BlockedUsersView(
                currentUserID: me.uid, store: chatStore,
                onOpenProfile: { profileUserID = $0 }
            )
            .voicePlaybackHeader()
        } else if page == .presencePrivacy {
            PresencePrivacySettingsView(store: chatStore, grouped: grouped)
                .id(ObjectIdentifier(chatStore))
        } else if page == .readReceiptPrivacy {
            ReadReceiptPrivacySettingsView(store: chatStore, grouped: grouped)
                .id(ObjectIdentifier(chatStore))
        } else if page == .notifications {
            PushNotificationSettingsPage(
                notifications: notifications, store: chatStore,
                isSigningOut: isSigningOut, grouped: grouped
            ) {
                notificationDiagnostics
            }
        } else if page == .reactions {
            ReactionManagementView(library: chatStore.stickers, currentUserID: me.uid)
                .voicePlaybackHeader()
        } else if page == .stickerPacks {
            StickerPackManagementView(library: chatStore.stickers, currentUserID: me.uid)
                .voicePlaybackHeader()
        } else if grouped {
            Form {
                Section {
                    pageRows(page, showsDividers: false)
                }
                if page == .conversations {
                    Section("Stickers") {
                        autoSortPacksRow
                        autoSortFavoritesRow
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(page.title)
            .voicePlaybackHeader()
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Label(page.title, systemImage: page.symbol)
                        .font(.title2.weight(.semibold))
                    VStack(alignment: .leading, spacing: 16) {
                        pageRows(page, showsDividers: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(
                        colorScheme == .dark ? Color.white.opacity(0.07) : Color.white,
                        in: RoundedRectangle(cornerRadius: 18))
                }
                .frame(maxWidth: 620)
                .padding(32)
                .frame(maxWidth: .infinity)
            }
            .background(ChahuaTheme.conversationBackground(for: colorScheme))
            .navigationTitle(page.title)
            .voicePlaybackHeader()
        }
    }

    @ViewBuilder
    private func pageRows(_ page: SettingsPage, showsDividers: Bool) -> some View {
        switch page {
        case .language, .reactions, .stickerPacks, .presencePrivacy, .readReceiptPrivacy,
            .notifications,
            .friendRequestPermission, .blockedUsers, .savedMessages:
            EmptyView()
        case .appearance:
            Picker("Color scheme", selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            }
            if showsDividers { Divider() }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Message text size", systemImage: "textformat.size")
                    Spacer()
                    Text(MessageTextSizePreference.option(messageTextSize).title)
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(MessageTextSizePreference.option(messageTextSize).rawValue) },
                        set: { messageTextSize = Int($0.rounded()) }
                    ),
                    in: Double(
                        MessageTextSizePreference.allowedValues.lowerBound)...Double(
                            MessageTextSizePreference.allowedValues.upperBound),
                    step: 1
                )
                .accessibilityLabel("Message text size")
                .accessibilityValue(Text(MessageTextSizePreference.option(messageTextSize).title))
                HStack {
                    Text("Smallest")
                    Spacer()
                    Text("Default")
                    Spacer()
                    Text("Largest")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(
                    "Default follows system text size. Other sizes override it for messages and the composer."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if showsDividers { Divider() }
            VStack(alignment: .leading, spacing: 12) {
                Text("Unread badge color")
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 44, maximum: 52), spacing: 8)],
                    alignment: .leading, spacing: 8
                ) {
                    ForEach(ConversationUnreadBadgeColor.allCases) { option in
                        Button {
                            unreadBadgeColor = option.rawValue
                        } label: {
                            Circle()
                                .fill(option.color)
                                .frame(width: 30, height: 30)
                                .overlay {
                                    if unreadBadgeColor == option.rawValue {
                                        Image(systemName: "checkmark")
                                            .font(.caption.bold())
                                            .foregroundStyle(.white)
                                    }
                                }
                                .padding(3)
                                .overlay {
                                    Circle()
                                        .strokeBorder(
                                            unreadBadgeColor == option.rawValue
                                                ? option.color : .clear, lineWidth: 2)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(option.localizedTitle)
                        .accessibilityAddTraits(
                            unreadBadgeColor == option.rawValue ? .isSelected : [])
                    }
                }
                Button("Reset to default") {
                    unreadBadgeColor = ConversationUnreadBadgeColor.default.rawValue
                }
                .disabled(unreadBadgeColor == ConversationUnreadBadgeColor.default.rawValue)
            }
        case .conversations:
            Picker(
                "Open chats at",
                selection: Binding(
                    get: { displayValues.resumeLastPosition },
                    set: { chatStore.displayPreferences.setResumeLastPosition($0, for: me.uid) })
            ) {
                Text("First unread message").tag(false)
                Text("Last reading position").tag(true)
            }
            Toggle(
                "Show 'Threads' in Messages",
                isOn: Binding(
                    get: { displayValues.showThreadsInMessages },
                    set: { chatStore.displayPreferences.setShowThreadsInMessages($0, for: me.uid) })
            )
            .toggleStyle(.switch)
            Toggle(
                "Show all message avatars",
                isOn: Binding(
                    get: { displayValues.showAllAvatars },
                    set: { chatStore.displayPreferences.setShowAllAvatars($0, for: me.uid) })
            )
            .toggleStyle(.switch)
            Toggle(
                "Show avatars and names in DMs",
                isOn: Binding(
                    get: { displayValues.showDmDetails },
                    set: { chatStore.displayPreferences.setShowDmDetails($0, for: me.uid) })
            )
            .toggleStyle(.switch)
            #if os(macOS)
                Toggle(
                    "Show chat name in window title",
                    isOn: Binding(
                        get: { displayValues.showChatWindowTitle },
                        set: {
                            chatStore.displayPreferences.setShowChatWindowTitle($0, for: me.uid)
                        })
                )
                .toggleStyle(.switch)
                Toggle(
                    "Pause following when the window loses focus",
                    isOn: Binding(
                        get: { displayValues.pauseFollowingOnBlur },
                        set: {
                            chatStore.displayPreferences.setPauseFollowingOnBlur($0, for: me.uid)
                        })
                )
                .toggleStyle(.switch)
            #endif
            Toggle(
                "Hide blocked users’ group messages",
                isOn: Binding(
                    get: { displayValues.hideBlockedGroupMessages },
                    set: { chatStore.setHideBlockedGroupMessages($0, for: me.uid) })
            )
            .toggleStyle(.switch)
            if displayValues.hideBlockedGroupMessages, chatStore.blockListRefreshFailed {
                Button("Couldn’t update blocked users. Retry") {
                    chatStore.refreshBlockedGroupUsers()
                }
            }
            AccountChatPreferenceRow(store: chatStore, accountUID: me.uid, preference: .membership)
                .id("membership-\(me.uid)-\(chatStore.sessionRevision)")
            AccountChatPreferenceRow(
                store: chatStore, accountUID: me.uid, preference: .unreadMessages
            )
            .id("unread-\(me.uid)-\(chatStore.sessionRevision)")
            if showsDividers {
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text("Stickers").font(.headline)
                    autoSortPacksRow
                    autoSortFavoritesRow
                }
            }
        case .storage:
            if let mediaContext, let historyCache = chatStore.historyCache {
                MediaCacheSettingsSection(context: mediaContext, historyCache: historyCache)
                    .id(me.uid)
                if showsDividers { Divider() }
            }
            if let reset = chatStore.onResetLocalDatabase {
                LocalDatabaseResetButton {
                    Task { await reset(me.uid) }
                }
                .disabled(isSigningOut)
            }
        case .diagnostics:
            DiagnosticsSettingsRows()
        }
    }

    private struct LocalDatabaseResetButton: View {
        @State private var confirmsReset = false
        let action: () -> Void

        var body: some View {
            Button(role: .destructive) {
                confirmsReset = true
            } label: {
                Text("Reset Local Database").foregroundStyle(.red)
            }
            .alert("Reset the local database?", isPresented: $confirmsReset) {
                Button("Reset Local Database", role: .destructive, action: action)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "This permanently deletes downloaded messages, drafts, and unsent messages for this account and resets local preferences. You will stay signed in. Messages on the server will not be deleted."
                )
            }
        }
    }

    @ViewBuilder
    private var notificationDiagnostics: some View {
        LabeledContent("Authorization", value: authorizationDescription)
        LabeledContent(
            "APNs environment", value: environmentDescription(notifications.apnsEnvironment))
        #if os(macOS)
            LabeledContent(
                "Signed entitlement",
                value: environmentDescription(notifications.signedEnvironment))
            if let configured = notifications.configuredEnvironment,
                let signed = notifications.signedEnvironment, configured != signed
            {
                Text(
                    "The build configuration differs from its signed APNs entitlement. The signed environment is used for registration."
                )
                .font(.footnote)
                .foregroundStyle(.orange)
            } else if notifications.signedEnvironment == nil {
                Text(
                    "No signed APNs entitlement was found. Push delivery requires a signed app with the Push Notifications capability."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        #endif
        LabeledContent("Device token") {
            if let suffix = notifications.deviceTokenSuffix {
                Text(verbatim: "…\(suffix)")
                    .monospaced()
                    .textSelection(.enabled)
            } else {
                Text("Not received")
            }
        }
        LabeledContent("Backend registration") {
            HStack {
                if notifications.isRegistering {
                    ProgressView().controlSize(.small)
                }
                Text(registrationDescription)
            }
        }
        if let registered = notifications.backendEnvironment {
            LabeledContent(
                "Registered environment", value: environmentDescription(registered))
        }
        if let error = notifications.registrationError {
            Text(verbatim: error).foregroundStyle(.red)
        }
        if notifications.canDisableNotifications && !notifications.isRegistered {
            Button("Retry registration") {
                Task { await notifications.refreshAuthorization() }
            }
            .disabled(
                notifications.isRegistering || notifications.isUnregistering || isSigningOut
            )
        }
        Button("Open System Settings") { notifications.openSystemSettings() }
    }

    private func environmentDescription(_ environment: APNsEnvironment?) -> String {
        switch environment {
        case .sandbox: AppLanguage.localized("Sandbox")
        case .production: AppLanguage.localized("Production")
        case nil: AppLanguage.localized("Unavailable")
        }
    }

    private var authorizationDescription: String {
        switch notifications.authorizationStatus {
        case .notDetermined: AppLanguage.localized("Not requested")
        case .denied: AppLanguage.localized("Denied")
        case .authorized: AppLanguage.localized("Allowed")
        case .provisional: AppLanguage.localized("Quiet delivery")
        #if os(iOS)
            case .ephemeral: AppLanguage.localized("Temporary access")
        #endif
        @unknown default: AppLanguage.localized("Unknown")
        }
    }

    private var registrationDescription: String {
        if notifications.isUnregistering { return AppLanguage.localized("Unregistering…") }
        if notifications.notificationsDisabled {
            return AppLanguage.localized("Disabled on this device")
        }
        if notifications.isRegistering { return AppLanguage.localized("Registering…") }
        return notifications.isRegistered
            ? AppLanguage.localized("Registered")
            : AppLanguage.localized("Not registered")
    }
}

private struct StickerSortRow: View {
    @ObservedObject var library: StickerLibrary
    let packs: Bool

    var body: some View {
        if packs {
            Toggle(
                "Auto-sort sticker packs",
                isOn: Binding(get: { library.autoSortPacks }, set: library.setAutoSortPacks))
        } else {
            Toggle(
                "Auto-sort favorite stickers",
                isOn: Binding(
                    get: { library.autoSortFavorites }, set: library.setAutoSortFavorites))
        }
    }
}

private struct AccountChatPreferenceRow: View {
    enum Preference {
        case membership, unreadMessages

        var title: LocalizedStringKey {
            switch self {
            case .membership: "Show group membership messages"
            case .unreadMessages: "Show unread message count"
            }
        }

        var explanation: LocalizedStringKey {
            switch self {
            case .membership: "Show join and leave messages when the group policy allows them."
            case .unreadMessages:
                "Count unread messages instead of chats in tabs, the back button, and the app badge. Archive always counts conversations."
            }
        }

        var unavailable: LocalizedStringKey {
            switch self {
            case .membership: "Membership message preference is unavailable."
            case .unreadMessages: "Unread count preference is unavailable."
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .membership: "show-membership-messages-toggle"
            case .unreadMessages: "show-unread-message-count-toggle"
            }
        }
    }

    @ObservedObject var store: ChatStore
    let accountUID: Int32
    let preference: Preference
    private let sessionRevision: Int
    @State private var isSaving = false
    @State private var pendingChoice: Bool?
    @State private var failedChoice: Bool?
    @State private var saveError: String?

    init(store: ChatStore, accountUID: Int32, preference: Preference) {
        self.store = store
        self.accountUID = accountUID
        self.preference = preference
        sessionRevision = store.sessionRevision
    }

    private var authorized: Bool {
        store.currentUserProfile?.uid == accountUID && store.sessionRevision == sessionRevision
    }

    private var savedValue: Bool? {
        guard authorized else { return nil }
        switch preference {
        case .membership: return store.currentUserProfile?.showMembershipMessages
        case .unreadMessages: return store.currentUserProfile?.showUnreadMessageCount
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let savedValue {
                HStack {
                    Toggle(
                        preference.title,
                        isOn: Binding(
                            get: { pendingChoice ?? savedValue },
                            set: { value in Task { await save(value) } })
                    )
                    .toggleStyle(.switch)
                    .disabled(isSaving)
                    .accessibilityIdentifier(preference.accessibilityIdentifier)
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Saving…")
                    }
                }
            } else {
                Text(preference.unavailable)
                    .foregroundStyle(.secondary)
            }
            Text(preference.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let saveError {
                Text(saveError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                if let failedChoice {
                    Button("Retry") { Task { await save(failedChoice) } }
                        .disabled(isSaving || !authorized)
                }
            }
        }
    }

    private func save(_ value: Bool) async {
        guard authorized, !isSaving, savedValue != nil else { return }
        isSaving = true
        pendingChoice = value
        failedChoice = nil
        saveError = nil
        defer {
            pendingChoice = nil
            isSaving = false
        }
        do {
            switch preference {
            case .membership:
                _ = try await store.updateChatSettings(showMembershipMessages: value)
            case .unreadMessages:
                _ = try await store.updateChatSettings(showUnreadMessageCount: value)
            }
            // The shared store applies only the server-confirmed account preference.
        } catch is CancellationError {} catch {
            guard authorized else { return }
            failedChoice = value
            saveError = error.localizedDescription
        }
    }
}

private struct SettingsSignOutButton: View {
    let accountID: Int32
    let username: String
    let sessionRevision: Int
    let isBusy: Bool
    let hasLocalWork: () -> Bool
    let onSignOut: () -> Void
    @Environment(\.settingsUsesSplitLayout) private var usesSplitLayout

    private struct Request {
        let accountID: Int32
        let sessionRevision: Int
        let warnsAboutLocalWork: Bool
    }
    @State private var request: Request?

    var body: some View {
        Button(role: .destructive) {
            guard !isBusy else { return }
            request = Request(
                accountID: accountID, sessionRevision: sessionRevision,
                warnsAboutLocalWork: hasLocalWork())
        } label: {
            Label("Sign out…", systemImage: "rectangle.portrait.and.arrow.right")
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                    .frame(minHeight: 32)
                #else
                    .frame(minHeight: usesSplitLayout ? 44 : nil)
                #endif
                .contentShape(Rectangle())
        }
        .foregroundStyle(.red)
        .disabled(isBusy)
        .alert(
            "Sign out of \(username)?",
            isPresented: Binding(
                get: { request != nil },
                set: { if !$0 { request = nil } }),
            presenting: request
        ) { pending in
            Button("Cancel", role: .cancel) {}
            Button("Sign out", role: .destructive) {
                guard pending.accountID == accountID,
                    pending.sessionRevision == sessionRevision, !isBusy
                else { return }
                onSignOut()
            }
        } message: { pending in
            if pending.warnsAboutLocalWork {
                Text(
                    "Signing out removes this account’s drafts and queued messages from this device. Messages already sent, or whose delivery couldn’t be confirmed, may still exist on the server."
                )
            } else {
                Text("You’ll need to sign in again to see your chats on this device.")
            }
        }
        .onChange(of: accountID) { _, _ in request = nil }
        .onChange(of: sessionRevision) { _, _ in request = nil }
    }
}
