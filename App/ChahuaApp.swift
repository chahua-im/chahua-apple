//
//  ChahuaApp.swift
//  chahua-ios
//

import SwiftUI

@main
struct ChahuaApp: App {
    #if os(iOS)
        @UIApplicationDelegateAdaptor(PushAppDelegate.self) private var pushDelegate
    #else
        @NSApplicationDelegateAdaptor(PushAppDelegate.self) private var pushDelegate
    #endif
    @AppStorage(AppLanguage.storageKey) private var appLanguageRawValue = AppLanguage.system
        .rawValue
    private var appLanguage: AppLanguage {
        AppLanguage(rawValue: appLanguageRawValue) ?? .system
    }

    private let compositionRoot: AppCompositionRoot?
    #if os(macOS)
        private let updater: MacAppUpdater
    #endif

    init() {
        // Hosted tests and SwiftUI previews must not start production services or
        // contend with the running app for its exclusive media-cache lock.
        #if DEBUG || TIMELINE_PROFILING
            if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
                || ProcessInfo.processInfo.arguments.contains("-fixture-gallery")
                || ProcessInfo.processInfo.arguments.contains("-bubble-timeline")
                || ProcessInfo.processInfo.arguments.contains("-message-status-preview")
            {
                compositionRoot = nil
                #if os(macOS)
                    updater = MacAppUpdater(productionServicesEnabled: false)
                #endif
                return
            }
        #endif
        if NSClassFromString("XCTestCase") != nil {
            compositionRoot = nil
        } else {
            compositionRoot = AppCompositionRoot(
                apiConfiguration: AppConfiguration.apiConfiguration)
        }
        #if os(macOS)
            updater = MacAppUpdater(productionServicesEnabled: compositionRoot != nil)
        #endif
        pushDelegate.coordinator = compositionRoot?.notifications
        #if os(iOS)
            pushDelegate.outboxRefresh = compositionRoot?.outboxRefresh
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("-fixture-gallery") {
                        FixtureGalleryView()
                    } else if ProcessInfo.processInfo.arguments.contains("-message-status-preview")
                    {
                        MessageDeliveryStatusPreview()
                    } else {
                        appRoot
                    }
                #else
                    appRoot
                #endif
            }
            // Update existing windows and their presented sheets on Language Save.
            .environment(\.locale, appLanguage.locale)
            .onChange(of: appLanguageRawValue) { _, _ in
                pushDelegate.registerNotificationActions()
            }
            .modifier(ConversationWindowPresentation())
            #if os(macOS)
                .modifier(MacConversationWindowChrome())
            #endif
        }
        .environment(\.locale, appLanguage.locale)
        #if os(macOS)
            .windowStyle(.hiddenTitleBar)
            .windowToolbarStyle(.unified)
            .windowResizability(.contentMinSize)
            .conversationWindowDefaults()
            .commands {
                MacAppUpdateCommands(updater: updater, language: appLanguage)
            }
        #endif
    }

    @ViewBuilder
    private var appRoot: some View {
        #if DEBUG || TIMELINE_PROFILING
            if ProcessInfo.processInfo.arguments.contains("-bubble-timeline") {
                TimelineBubbleFixtureView()
                    .modifier(ImageDetailPresentation())
            } else {
                productionRoot
            }
        #else
            productionRoot
        #endif
    }

    @ViewBuilder
    private var productionRoot: some View {
        if let compositionRoot {
            AppRootView(
                model: compositionRoot.sessionModel,
                chatStore: compositionRoot.chatStore,
                globalSearchHistory: compositionRoot.globalSearchHistory,
                mediaContext: { compositionRoot.mediaContext },
                realtimeCoordinator: compositionRoot.realtimeCoordinator,
                notifications: compositionRoot.notifications
            )
            .appAppearance()
            #if os(macOS)
                .frame(minWidth: ChatSplitMetrics.splitThreshold)
            #endif
        } else {
            Color.clear
                #if os(macOS)
                    .frame(minWidth: ChatSplitMetrics.splitThreshold)
                #endif
        }
    }
}
