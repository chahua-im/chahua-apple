import ChahuaAPI
import Combine
import SwiftUI

/// Only interactive additions to document tiles need a SwiftUI host. The timeline
/// continues to measure, reuse and open ordinary document rows natively.
struct TimelineFileControl: View {
    enum Kind {
        case audio(URL, String, MessageResponse?)
        case disclosure(
            expanded: Bool, extra: Int, failed: Bool, uploading: Bool, toggle: () -> Void)
    }

    let kind: Kind
    let enabled: Bool

    var body: some View {
        Group {
            switch kind {
            case .audio(let url, let id, let message):
                AudioFilePlayback(url: url, fileID: id, message: message)
                    .id(
                        AudioFileIdentity(
                            url: url, fileID: id, messageID: message?.id, chatID: message?.chatId))
            case .disclosure(let expanded, let extra, let failed, let uploading, let toggle):
                Button(action: toggle) {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        if expanded {
                            Text("Collapse files")
                        } else if extra == 1 {
                            Text("Show 1 more file")
                        } else {
                            Text("Show \(extra) more files")
                        }
                        if failed {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                                .accessibilityLabel("Upload failed")
                        } else if uploading {
                            ProgressView().controlSize(.small).accessibilityLabel(
                                "Waiting to upload")
                        }
                    }
                    .font(.callout.weight(.medium))
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .disabled(!enabled)
        .background(.background)
        .environment(\.locale, AppLanguage.selected.locale)
    }
}

private struct AudioFileIdentity: Hashable {
    let url: URL
    let fileID: String
    let messageID: MessageID?
    let chatID: String?
}

struct AudioFilePlayback: View {
    let url: URL
    @ObservedObject private var session = VoicePlaybackSession.shared
    @StateObject private var local: VoicePlaybackController

    init(url: URL, fileID: String, message: MessageResponse?) {
        self.url = url
        _local = StateObject(
            wrappedValue: VoicePlaybackController.controller(
                for: message, url: url, reusing: nil, fileID: fileID))
    }

    var body: some View {
        let controller =
            session.controller.flatMap { active in
                active.identity != nil && active.identity == local.identity ? active : nil
            } ?? local
        AudioFileTransport(controller: controller, url: url)
            .id(ObjectIdentifier(controller))
    }
}

private struct AudioFileTransport: View {
    @ObservedObject var controller: VoicePlaybackController
    let url: URL
    private final class Lease: ObservableObject {}
    @StateObject private var lease = Lease()
    @GestureState private var drag: (start: TimeInterval, preview: TimeInterval)?

    private var position: TimeInterval { drag?.preview ?? controller.position }

    private var actionLabel: Text {
        if controller.wantsPlayback { return Text("Cancel audio loading") }
        if controller.error != nil { return Text("Retry audio playback") }
        return controller.isPlaying ? Text("Pause audio") : Text("Play audio")
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                controller.toggle(url: url)
            } label: {
                Group {
                    if controller.wantsPlayback {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(
                            systemName: controller.error != nil
                                ? "arrow.clockwise"
                                : controller.isPlaying ? "pause.fill" : "play.fill")
                    }
                }
                .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel(actionLabel)
            if let error = controller.error {
                Text(verbatim: error).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                track
                if controller.duration > 0 {
                    Text(
                        verbatim:
                            "\(voicePlaybackTime(position)) / \(voicePlaybackTime(controller.duration))"
                    )
                    .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
        }
        .padding(.trailing, 12)
        .frame(height: BubbleMediaLayout.controlHeight)
        .onAppear { controller.retainRow(ObjectIdentifier(lease)) }
        .onDisappear { controller.releaseRow(ObjectIdentifier(lease)) }
    }

    private var track: some View {
        GeometryReader { geometry in
            let duration = controller.duration
            let width = geometry.size.width
            let fraction = duration > 0 ? min(1, max(0, position / duration)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.3)).frame(height: 4)
                Capsule().fill(Color.accentColor).frame(width: width * fraction, height: 4)
                if duration > 0 {
                    Circle().fill(Color.accentColor).frame(width: 10, height: 10)
                        .offset(x: max(0, width - 10) * fraction)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8)
                    .updating($drag) { value, drag, _ in
                        guard duration > 0, width > 0,
                            drag != nil
                                || abs(value.translation.width) >= abs(value.translation.height)
                        else { return }
                        drag = (
                            drag?.start ?? controller.position,
                            min(1, max(0, value.location.x / width)) * duration
                        )
                    }
                    .onEnded { value in
                        guard duration > 0, width > 0, let drag else { return }
                        let target = min(1, max(0, value.location.x / width)) * duration
                        // Returning to the thumb must not rewind audio that kept playing.
                        if abs(target - drag.start) > duration / (2 * width) {
                            controller.seek(to: target)
                        }
                    }
                    .exclusively(
                        before: SpatialTapGesture().onEnded { value in
                            guard width > 0, duration > 0 else { return }
                            controller.seek(to: value.location.x / width * duration)
                        }))
        }
        .frame(minWidth: 48)
        .allowsHitTesting(controller.duration > 0)
        .accessibilityElement()
        .accessibilityLabel("Audio position")
        .accessibilityValue(
            Text("\(voicePlaybackTime(position)) of \(voicePlaybackTime(controller.duration))")
        )
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: controller.seek(to: controller.position + 5)
            case .decrement: controller.seek(to: controller.position - 5)
            @unknown default: break
            }
        }
        .accessibilityHidden(controller.duration <= 0)
    }
}

extension TimelineMediaView {
    func configureFileControls(
        _ binding: TimelineRowBinding, row: TimelineMessageRow,
        attachments: [TimelineMediaAttachment], mediaFrame: CGRect, frames: inout [CGRect]
    ) {
        let enabled = !binding.context.isInteractionPreview && !binding.actions.isSelectingMessages
        let height = BubbleMediaLayout.controlHeight
        var index = 0
        for item in frames.indices {
            let attachment = attachments[item]
            guard let url = attachment.audioURL else { continue }
            frames[item].size.height -= height
            let rect = CGRect(x: 0, y: frames[item].maxY, width: mediaFrame.width, height: height)
            let control = TimelineFileControl(
                kind: .audio(url, attachment.id, row.entry.remoteMessage), enabled: enabled)
            installFileControl(control, at: index, frame: rect)
            index += 1
        }
        let extra = attachments.count - BubbleMediaLayout.collapsedFileCount
        if extra > 0, let expanded = row.displayOptions?.filesExpanded {
            var failed = false
            var uploading = false
            for case .local(let item) in attachments.dropFirst(frames.count) {
                if item.failure != nil {
                    failed = true
                    break
                }
                if !item.isUploaded { uploading = true }
            }
            let toggle = binding.actions.toggleDisplayOption
            let key = row.entry.stableKey
            let control = TimelineFileControl(
                kind: .disclosure(
                    expanded: expanded, extra: extra,
                    failed: failed, uploading: uploading, toggle: { toggle?(key, .files) }),
                enabled: enabled && toggle != nil)
            let rect = CGRect(
                x: 0, y: mediaFrame.height - height, width: mediaFrame.width, height: height)
            installFileControl(control, at: index, frame: rect)
            index += 1
        }
        clearFileControls(after: index)
    }

    func installFileControl(_ content: TimelineFileControl, at index: Int, frame: CGRect) {
        let host: TimelineFileControlHost
        if fileControls.indices.contains(index) {
            host = fileControls[index]
            host.rootView = content
        } else {
            host = TimelineFileControlHost(rootView: content)
            #if os(macOS)
                host.sizingOptions = []
            #endif
            fileControls.append(host)
            addSubview(host)
        }
        host.frame = frame
    }

    func clearFileControls(after count: Int = 0) {
        while fileControls.count > count { fileControls.removeLast().removeFromSuperview() }
    }
}
