#if os(iOS)
    import Combine
    import SwiftUI
    import UIKit

    struct ConversationScreenshotPresentation: ViewModifier {
        @Binding var request: ConversationScreenshotRequest?
        @StateObject private var model = ConversationScreenshotPreviewModel()

        func body(content: Content) -> some View {
            // The cover owns cleanup, not the preview's appearance: presenting
            // the system Share sheet must keep the image and PNG alive.
            content.fullScreenCover(item: $request, onDismiss: { model.tearDown() }) { request in
                ConversationScreenshotPreview(request: request, model: model)
            }
        }
    }

    struct ConversationScreenshotPreview: View {
        let request: ConversationScreenshotRequest
        @ObservedObject fileprivate var model: ConversationScreenshotPreviewModel
        @Environment(\.dismiss) private var dismiss
        @Environment(\.mediaContext) private var mediaContext
        @State private var retryRevision = 0

        var body: some View {
            VStack(spacing: 18) {
                header
                Group {
                    if let image = model.image {
                        ConversationScreenshotCanvas(image: image)
                            .padding(.horizontal, 16)
                            .safeAreaInset(edge: .bottom, spacing: 16) {
                                exportActions
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 8)
                            }
                    } else if let error = model.generationError {
                        ContentUnavailableView {
                            Label(
                                "Couldn’t generate screenshot",
                                systemImage: "photo.badge.exclamationmark")
                        } description: {
                            Text(verbatim: error)
                        } actions: {
                            Button("Retry") { retryRevision += 1 }
                        }
                    } else {
                        VStack(spacing: 16) {
                            ProgressView("Generating screenshot…")
                            ConversationScreenshotMediaStage(view: model.mediaStage)
                                .frame(width: 240, height: 180)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, 8)
            .background(
                Color(
                    uiColor: request.isDark ? .secondarySystemBackground : .systemGroupedBackground
                )
                .ignoresSafeArea()
            )
            .overlay {
                if model.isExporting {
                    ProgressView()
                        .padding(20)
                        .modifier(ChatGlassSurface(shape: Circle()))
                        .allowsHitTesting(false)
                }
            }
            .modifier(MessageActionFeedbackPresentation(feedback: $model.feedback))
            .alert(
                "Couldn’t export image",
                isPresented: Binding(
                    get: { model.exportError != nil },
                    set: { if !$0 { model.exportError = nil } }
                )
            ) {
                Button("OK") { model.exportError = nil }
            } message: {
                Text(verbatim: model.exportError ?? "")
            }
            .preferredColorScheme(request.isDark ? .dark : .light)
            .task(id: retryRevision) {
                await model.generate(request, mediaContext: mediaContext)
            }
            .sheet(item: $model.shareRequest) { share in
                ConversationScreenshotShareSheet(provider: share.provider) { error in
                    model.shareRequest = nil
                    if let error { model.exportError = error.localizedDescription }
                }
            }
        }

        private var header: some View {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .modifier(ChatGlassSurface(shape: Circle(), isInteractive: true))
                .accessibilityLabel("Close")

                VStack(spacing: 2) {
                    Text("Long Screenshot")
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)

                Color.clear
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
        }

        private var subtitle: String {
            guard let size = model.pixelSize else { return request.messageCountText }
            let width = Int(size.width).formatted(.number.locale(request.locale))
            let height = Int(size.height).formatted(.number.locale(request.locale))
            let dimensions = AppLanguage.localized(
                "\(width) × \(height) px", language: AppLanguage(rawValue: request.language))
            return "\(request.messageCountText) · \(dimensions)"
        }

        private var exportActions: some View {
            HStack(alignment: .top, spacing: 8) {
                exportButton("Copy", systemImage: "document.on.document", action: .copy)
                exportButton(
                    "Save to Photos", systemImage: "square.and.arrow.down", action: .save)
                exportButton("Share", systemImage: "square.and.arrow.up", action: .share)
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: 520)
            .modifier(ChatGlassSurface(shape: Capsule(style: .circular), isInteractive: true))
            .shadow(color: .black.opacity(request.isDark ? 0.2 : 0.08), radius: 16, y: 6)
            .disabled(model.isExporting)
        }

        private func exportButton(
            _ title: LocalizedStringKey, systemImage: String,
            action: ConversationScreenshotPreviewModel.ExportAction
        ) -> some View {
            Button {
                model.export(action)
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: systemImage)
                        .font(.title2)
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @MainActor
    private final class ConversationScreenshotPreviewModel: ObservableObject {
        @Published private(set) var image: UIImage?
        @Published private(set) var generationError: String?
        @Published private(set) var isExporting = false
        @Published var exportError: String?
        @Published var feedback: String?
        @Published var shareRequest: ConversationScreenshotShareRequest?
        let mediaStage = UIView(frame: CGRect(x: 0, y: 0, width: 240, height: 180))
        private var result: ConversationScreenshotResult?
        private var exportTask: Task<Void, Never>?
        private var generation = UUID()

        var pixelSize: CGSize? { result?.pixelSize }

        enum ExportAction: Equatable { case share, save, copy }

        func generate(_ request: ConversationScreenshotRequest, mediaContext: AppMediaContext?)
            async
        {
            guard result == nil else { return }
            let generation = UUID()
            self.generation = generation
            generationError = nil
            do {
                let rendered = try await ConversationScreenshotRenderer.render(
                    request, mediaContext: mediaContext, mediaPresentation: mediaStage)
                guard !Task.isCancelled, self.generation == generation else {
                    rendered.removeTemporaryFile()
                    return
                }
                guard let image = UIImage(contentsOfFile: rendered.fileURL.path) else {
                    rendered.removeTemporaryFile()
                    generationError = AppLanguage.localized("Unable to create the screenshot.")
                    return
                }
                result = rendered
                self.image = image
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self.generation == generation else { return }
                generationError = error.localizedDescription
            }
        }

        func export(_ action: ExportAction) {
            guard let result, !isExporting else { return }
            let item = MessageImageItem(
                id: result.fileURL.lastPathComponent, url: result.fileURL,
                contentType: "image/png", fileName: "Chahua.png",
                width: Int(result.pixelSize.width), height: Int(result.pixelSize.height))
            isExporting = true
            exportTask = Task { [weak self] in
                defer {
                    self?.isExporting = false
                    self?.exportTask = nil
                }
                do {
                    switch action {
                    case .save:
                        let saved = try await ImageDetailSave.save(item, mediaContext: nil)
                        guard !Task.isCancelled else { return }
                        if saved { self?.announce(AppLanguage.localized("Image saved")) }
                    case .copy, .share:
                        let export = try await ImageDetailImageExport.prepare(
                            from: item, mediaContext: nil)
                        try Task.checkCancellation()
                        guard let self else { return }
                        if action == .copy {
                            try export.copyToPasteboard()
                            announce(AppLanguage.localized("Copied"))
                        } else {
                            shareRequest = ConversationScreenshotShareRequest(
                                provider: export.makeItemProvider())
                        }
                    }
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.exportError = error.localizedDescription
                }
            }
        }

        func tearDown() {
            generation = UUID()
            exportTask?.cancel()
            exportTask = nil
            isExporting = false
            image = nil
            result?.removeTemporaryFile()
            result = nil
            shareRequest = nil
        }

        private func announce(_ message: String) {
            feedback = message
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    private struct ConversationScreenshotShareRequest: Identifiable {
        let id = UUID()
        let provider: NSItemProvider
    }

    // WebKit suspends video decoding in detached views. An actual thumbnail in
    // the loading screen lets its paused first frame prepare without borrowing a
    // window, inventing visibility, or attaching the offscreen transcript itself.
    private struct ConversationScreenshotMediaStage: UIViewRepresentable {
        let view: UIView

        func makeUIView(context: Context) -> UIView {
            view.clipsToBounds = true
            view.isUserInteractionEnabled = false
            return view
        }

        func updateUIView(_ view: UIView, context: Context) {}
    }

    // The existing image export supplies an image data provider, not a file URL.
    // UIKit is needed to pass that provider to the system share sheet, preserving
    // image Copy behavior and the encoded PNG in receiving apps.
    private struct ConversationScreenshotShareSheet: UIViewControllerRepresentable {
        let provider: NSItemProvider
        let onComplete: (Error?) -> Void

        func makeUIViewController(context: Context) -> UIActivityViewController {
            let controller = UIActivityViewController(
                activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: [provider]))
            controller.completionWithItemsHandler = { _, _, _, error in
                Task { @MainActor in onComplete(error) }
            }
            return controller
        }

        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
#endif
