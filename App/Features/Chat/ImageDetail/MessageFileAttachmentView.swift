import ChahuaAPI
import Foundation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Files share one original-byte download across preview and export. Neither action decodes media.
struct MessageFileAttachmentView: View {
    let url: URL?
    let fileName: String
    let contentType: String
    var byteCount: Int64? = nil
    var state: AttachmentState = .available

    @State private var original: URL?
    @State private var preview: URL?
    @State private var export: URL?
    @State private var directory: URL?
    @State private var operation: Task<Void, Never>?
    @State private var isDownloading = false
    @State private var error: String?
    @State private var operationID = UUID()

    private var safeName: String {
        let name = (fileName as NSString).lastPathComponent
        return name.isEmpty || name == "." || name == ".." ? "Attachment" : name
    }
    private var typeLabel: String {
        UTType(mimeType: contentType)?.localizedDescription ?? contentType
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "doc.fill").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(safeName).font(.callout.weight(.medium)).lineLimit(2).truncationMode(
                        .middle)
                    Text(typeLabel).font(.caption).foregroundStyle(.secondary)
                    if let byteCount {
                        Text(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if state == .unavailable {
                Label("Attachment unavailable", systemImage: "nosign")
                    .font(.caption).foregroundStyle(.secondary)
            } else if isDownloading {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Downloading…").font(.caption)
                    Button("Cancel") { cancel() }
                }
            } else {
                HStack {
                    Button("Open", systemImage: "doc.text.magnifyingglass") {
                        prepare(exporting: false)
                    }
                    Button("Save File", systemImage: "square.and.arrow.down") {
                        prepare(exporting: true)
                    }
                    if let original {
                        ShareLink(item: original) {
                            Label("Share", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                        }
                    }
                }
                .font(.callout)
                .disabled(url == nil)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .quickLookPreview(
            Binding(
                get: { AttachmentTextPreview.supports(contentType) ? nil : preview },
                set: { preview = $0 })
        )
        .sheet(
            isPresented: Binding(
                get: { preview != nil && AttachmentTextPreview.supports(contentType) },
                set: { if !$0 { preview = nil } })
        ) {
            if let preview { AttachmentTextSheet(url: preview) }
        }
        .modifier(MessageFileExportPresentation(url: $export, onError: { error = $0 }))
        .onChange(of: state) { _, value in
            guard value == .unavailable else { return }
            cancel()
            preview = nil
            export = nil
            original = nil
            error = nil
            if let directory { try? FileManager.default.removeItem(at: directory) }
            directory = nil
        }
        .onDisappear {
            cancel()
            if let directory { try? FileManager.default.removeItem(at: directory) }
            directory = nil
            original = nil
        }
    }

    private func cancel() {
        operation?.cancel()
        operationID = UUID()
        operation = nil
        isDownloading = false
    }

    private func prepare(exporting: Bool) {
        guard state == .available, operation == nil, let url else { return }
        error = nil
        if let original {
            if exporting { export = original } else { preview = original }
            return
        }
        isDownloading = true
        let id = UUID()
        operationID = id
        operation = Task {
            defer {
                if operationID == id {
                    operation = nil
                    isDownloading = false
                }
            }
            guard !Task.isCancelled, operationID == id else { return }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                "chahua-file-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true)
                let destination = folder.appendingPathComponent(safeName)
                if url.isFileURL {
                    let copy = Task.detached(priority: .utility) {
                        try Task.checkCancellation()
                        try FileManager.default.copyItem(at: url, to: destination)
                        try Task.checkCancellation()
                    }
                    try await withTaskCancellationHandler {
                        try await copy.value
                    } onCancel: {
                        copy.cancel()
                    }
                } else {
                    guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                        url.host != nil
                    else {
                        throw URLError(.badURL)
                    }
                    let (downloaded, response) = try await URLSession.shared.download(from: url)
                    defer { try? FileManager.default.removeItem(at: downloaded) }
                    guard let response = response as? HTTPURLResponse,
                        (200..<300).contains(response.statusCode)
                    else { throw URLError(.badServerResponse) }
                    try Task.checkCancellation()
                    try FileManager.default.moveItem(at: downloaded, to: destination)
                }
                try Task.checkCancellation()
                guard operationID == id else {
                    try? FileManager.default.removeItem(at: folder)
                    return
                }
                directory = folder
                original = destination
                if exporting { export = destination } else { preview = destination }
            } catch {
                try? FileManager.default.removeItem(at: folder)
                if !Task.isCancelled, operationID == id { self.error = error.localizedDescription }
            }
        }
    }
}
