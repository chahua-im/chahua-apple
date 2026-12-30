import Foundation
import SwiftUI

nonisolated struct AttachmentTextPreview: Sendable {
    static func supports(_ contentType: String) -> Bool {
        let mime = contentType.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if mime.hasPrefix("audio/") || mime.hasPrefix("image/") || mime.hasPrefix("video/") {
            return false
        }
        if mime.hasPrefix("text/") || mime.hasSuffix("+json") || mime.hasSuffix("+xml") {
            return true
        }
        switch mime {
        case "application/ecmascript", "application/javascript", "application/json",
            "application/sql", "application/toml", "application/typescript", "application/xml",
            "application/yaml", "application/x-awk", "application/x-bash", "application/x-csh",
            "application/x-httpd-php", "application/x-javascript", "application/x-perl",
            "application/x-php", "application/x-python", "application/x-ruby",
            "application/x-sh", "application/x-shellscript", "application/x-tcl":
            return true
        default: return false
        }
    }

    let text: String
    let truncated: Bool

    init(url: URL) throws {
        let limit = 128 * 1024
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        truncated = bytes.count > limit
        text = String(decoding: bytes.prefix(limit), as: UTF8.self)
    }
}

struct AttachmentTextSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var preview: AttachmentTextPreview?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let preview {
                        if preview.truncated {
                            Text("Only the first 128 KiB are shown.").foregroundStyle(.secondary)
                        }
                        Text(verbatim: preview.text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    } else if let failure {
                        Text(verbatim: failure)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(url.lastPathComponent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: url)
                }
            }
        }
        .frame(minWidth: 280, idealWidth: 640, minHeight: 240, idealHeight: 480)
        .task(id: url) {
            do {
                let value = try await Task.detached(priority: .userInitiated) {
                    try AttachmentTextPreview(url: url)
                }.value
                if !Task.isCancelled { preview = value }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
