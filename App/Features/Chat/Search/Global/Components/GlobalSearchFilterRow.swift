import SwiftUI

struct GlobalSearchFilterRow: View {
    @State private var attachment: Attachment?
    @State private var dates = GlobalSearchDateRange()
    @State private var showsDatePicker = false
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var draftDates = GlobalSearchDateRange()
        @State private var sheetContentHeight: CGFloat = 460
    #endif

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("From", icon: "person")
                chip("In", icon: "bubble.left")
                attachmentMenu
                dateButton
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search filters")
    }

    private var attachmentMenu: some View {
        Menu {
            Picker("Has", selection: $attachment) {
                Text("No filter").tag(Optional<Attachment>.none)
                ForEach(Attachment.allCases, id: \.self) { option in
                    Label(option.title, systemImage: option.icon).tag(Optional(option))
                }
            }
            .pickerStyle(.inline)
        } label: {
            chip("Has", icon: "link", active: attachment != nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityValue(Text(attachment?.title ?? "No filter"))
        .accessibilityIdentifier("global-search-has")
    }

    private var dateButton: some View {
        Button {
            #if os(iOS)
                draftDates = dates
            #endif
            showsDatePicker = true
        } label: {
            chip("Date", icon: "calendar", active: !dates.isEmpty)
        }
        .buttonStyle(.plain)
        .accessibilityValue(dateValue)
        .accessibilityIdentifier("global-search-date")
        .popover(isPresented: $showsDatePicker, arrowEdge: .top) {
            #if os(iOS)
                let fittedHeight = sheetContentHeight + 64
                NavigationStack {
                    ScrollView {
                        GlobalSearchDatePicker(
                            range: $draftDates,
                            style: horizontalSizeClass == .compact ? .sheet : .popover
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 16)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            ceil(proxy.size.height)
                        } action: { newHeight in
                            if newHeight > 0, abs(sheetContentHeight - newHeight) > 1 {
                                sheetContentHeight = newHeight
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .navigationTitle("Date")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", systemImage: "xmark") { showsDatePicker = false }
                                .labelStyle(.iconOnly)
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", systemImage: "checkmark") {
                                dates = draftDates
                                showsDatePicker = false
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                }
                .frame(
                    idealWidth: horizontalSizeClass == .compact ? nil : 320,
                    idealHeight: horizontalSizeClass == .compact ? nil : min(fittedHeight, 600)
                )
                .presentationDetents([.height(fittedHeight)])
                .presentationDragIndicator(.hidden)
                .presentationCompactAdaptation(.sheet)
            #else
                GlobalSearchDatePicker(range: $dates, style: .popover)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(width: 296)
            #endif
        }
    }

    private var dateValue: Text {
        let format = Date.FormatStyle.dateTime.month(.abbreviated).day().year()
        return switch (dates.from, dates.to) {
        case (let from?, let to?): Text("\(from, format: format) – \(to, format: format)")
        case (let from?, nil): Text("Starting \(from, format: format)")
        case (nil, let to?): Text("Through \(to, format: format)")
        case (nil, nil): Text("No filter")
        }
    }

    private func chip(_ title: LocalizedStringKey, icon: String, active: Bool = false) -> some View
    {
        RoundChipLayout(isCircular: false) {
            HStack(spacing: 6) {
                Image(systemName: icon).accessibilityHidden(true)
                Text(title)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
        }
        .foregroundStyle(active ? Color.accentColor : Color.primary)
        .background(
            active ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07),
            in: Capsule(style: .circular)
        )
        .contentShape(Capsule(style: .circular))
    }

    private enum Attachment: CaseIterable, Hashable {
        case link, image, video, file, voice

        var title: LocalizedStringKey {
            switch self {
            case .link: LocalizedStringKey("Link")
            case .image: LocalizedStringKey("Image")
            case .video: LocalizedStringKey("Video")
            case .file: LocalizedStringKey("File")
            case .voice: LocalizedStringKey("Voice message")
            }
        }

        var icon: String {
            switch self {
            case .link: "link"
            case .image: "photo"
            case .video: "video"
            case .file: "doc"
            case .voice: "waveform"
            }
        }
    }
}
