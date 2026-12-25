import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum DiagnosticsReport {
    static let showsCopyKey = "diagnostics.showCopyOnFailure"

    static var platformVersion: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
            let platform = "macOS"
        #else
            let platform = "iOS/iPadOS"
        #endif
        return "\(platform) \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }

    static func json(at now: Date) throws -> Data {
        let (version, build) = AppConfiguration.version
        return try AppDiagnostics.shared.jsonReport(
            version: version, build: build, platform: platformVersion, at: now)
    }

    static func copy() -> String {
        guard let data = try? json(at: Date()) else {
            return AppLanguage.localized("Couldn’t copy diagnostics")
        }
        // SwiftUI has no write-only clipboard API for a button action.
        let text = String(decoding: data, as: UTF8.self)
        #if os(macOS)
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(text, forType: .string) else {
                return AppLanguage.localized("Couldn’t copy diagnostics")
            }
        #else
            UIPasteboard.general.string = text
        #endif
        return AppLanguage.localized("Copied")
    }
}

struct CopyFailureDiagnostics: View {
    @AppStorage(DiagnosticsReport.showsCopyKey) private var enabled = true
    @Binding var feedback: String?

    var body: some View {
        if enabled {
            Button {
                feedback = DiagnosticsReport.copy()
            } label: {
                Label("Copy Diagnostics", systemImage: "doc.on.doc")
            }
            .help("Copy Diagnostics")
        }
    }
}

struct HistoryFailureDiagnostics: View {
    let state: ConversationTimelineState
    @Binding var feedback: String?
    @Environment(\.chatHeaderInset) private var header
    @Environment(\.chatComposerInset) private var composer

    var body: some View {
        let above =
            state.content == .initialLoadFailed || state.olderEdgePresentation == .retryOlder
            || state.olderEdgePresentation == .retryNetworkHistory
        if above || state.newer == .failed {
            CopyFailureDiagnostics(feedback: $feedback)
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .padding(.trailing, 12)
                .padding(.top, header + 48)
                .padding(.bottom, composer + 48)
                .frame(
                    maxWidth: .infinity, maxHeight: .infinity,
                    alignment: above ? .topTrailing : .bottomTrailing)
        }
    }
}

struct DiagnosticsSettingsRows: View {
    @State private var document: DiagnosticsDocument?
    @State private var isExporting = false
    @State private var showsExportFailure = false
    @State private var filename = ""
    @State private var contentType = UTType.json
    @State private var copyFeedback: String?
    @AppStorage(DiagnosticsReport.showsCopyKey) private var showsCopyOnFailure = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(
                "Chahua keeps up to 15 minutes or 2 MiB of recent diagnostic events in memory while the app runs. The log does not include message content, attachments, or credentials and is never sent automatically."
            )
            .foregroundStyle(.secondary)
            Toggle("Show Copy Diagnostics on errors", isOn: $showsCopyOnFailure)
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading) { actions }
            }.buttonStyle(.bordered)
        }
        .modifier(MessageActionFeedbackPresentation(feedback: $copyFeedback))
        .fileExporter(
            isPresented: $isExporting, document: document, contentType: contentType,
            defaultFilename: filename
        ) { result in
            if case .failure = result {
                showsExportFailure = true
            }
        }
        .onChange(of: isExporting) { _, isExporting in
            // The exporter also clears its presentation binding when canceled.
            if !isExporting { document = nil }
        }
        .alert("Couldn’t export diagnostics", isPresented: $showsExportFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try a different save location.")
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Copy Diagnostics") { copyFeedback = DiagnosticsReport.copy() }
        Button("Export JSON", action: exportJSON)
        Button("Export Diagnostics", action: beginExport)
    }

    private func exportJSON() {
        let now = Date()
        do {
            let data = try DiagnosticsReport.json(at: now)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            filename = "chahua-diagnostics-\(formatter.string(from: now))"
            contentType = .json
            document = DiagnosticsDocument(data: data)
            isExporting = true
        } catch {
            showsExportFailure = true
        }
    }

    private func beginExport() {
        let (version, build) = AppConfiguration.version
        filename = "Chahua-Diagnostics"
        contentType = .plainText
        let header = """
            Chahua \(version) (\(build))
            \(DiagnosticsReport.platformVersion)


            """
        document = DiagnosticsDocument(data: AppDiagnostics.shared.snapshot(prefix: header))
        isExporting = true
    }
}

nonisolated private struct DiagnosticsDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText, .json]

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.init(data: data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
