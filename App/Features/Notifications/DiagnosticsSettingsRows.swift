import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSettingsRows: View {
    @State private var document: DiagnosticsDocument?
    @State private var isExporting = false
    @State private var showsExportFailure = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(
                "Chahua keeps up to 15 minutes or 2 MiB of recent diagnostic events in memory while the app runs. The log does not include message content, attachments, or credentials and is never sent automatically."
            )
            .foregroundStyle(.secondary)
            Button("Export Diagnostics", action: beginExport)
                .buttonStyle(.bordered)
        }
        .fileExporter(
            isPresented: $isExporting, document: document, contentType: .plainText,
            defaultFilename: "Chahua-Diagnostics"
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

    private func beginExport() {
        let (version, build) = AppConfiguration.version
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
            let platform = "macOS"
        #else
            let platform = "iOS/iPadOS"
        #endif
        let header = """
            Chahua \(version) (\(build))
            \(platform) \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)


            """
        document = DiagnosticsDocument(data: AppDiagnostics.shared.snapshot(prefix: header))
        isExporting = true
    }
}

nonisolated private struct DiagnosticsDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]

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
