import SwiftUI

struct GlobalSearchFilterRow: View {
    @Binding var attachment: GlobalSearchFilter.Attachment?
    @Binding var dates: GlobalSearchDateRange
    @Binding var isQueryFocused: Bool
    let isSuggestionActive: (GlobalSearchFilterDraft.Kind) -> Bool
    let onChooseSuggestion: (GlobalSearchFilterDraft.Kind) -> Void
    @State private var showsDatePicker = false
    @State private var datePickerFocus = GlobalSearchDatePickerFocus()
    #if os(macOS)
        @State private var showsAttachmentPicker = false
    #endif

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                suggestionButton("From", for: .sender)
                suggestionButton("In", for: .conversation)
                attachmentMenu
                dateButton
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search filters")
    }

    private func suggestionButton(
        _ title: LocalizedStringKey, for kind: GlobalSearchFilterDraft.Kind
    ) -> some View {
        let active = isSuggestionActive(kind)
        return Button {
            onChooseSuggestion(kind)
        } label: {
            chip(title, icon: kind.icon, active: active, chevron: false)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(kind == .sender ? "global-search-from" : "global-search-in")
    }

    private var attachmentMenu: some View {
        attachmentControl
            .accessibilityValue(Text(attachment?.title ?? "No filter"))
            .accessibilityIdentifier("global-search-has")
    }

    @ViewBuilder
    private var attachmentControl: some View {
        #if os(macOS)
            // The native menu label drops the capsule and disclosure icon on Mac.
            Button {
                showsAttachmentPicker = true
            } label: {
                chip("Has", icon: "link", active: attachment != nil)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showsAttachmentPicker, arrowEdge: .top) {
                GlobalSearchAttachmentOptions(selection: $attachment) {
                    showsAttachmentPicker = false
                }
            }
        #else
            Menu {
                Picker("Has", selection: $attachment) {
                    ForEach(GlobalSearchFilter.Attachment.allCases, id: \.self) { option in
                        Label(option.title, systemImage: option.icon).tag(Optional(option))
                    }
                    Text("No filter").tag(Optional<GlobalSearchFilter.Attachment>.none)
                }
                .pickerStyle(.inline)
            } label: {
                chip("Has", icon: "link", active: attachment != nil)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
        #endif
    }

    private var dateButton: some View {
        Button {
            datePickerFocus.suspend($isQueryFocused)
            showsDatePicker = true
        } label: {
            chip("Date", icon: "calendar", active: !dates.isEmpty)
        }
        .buttonStyle(.plain)
        .accessibilityValue(dates.filterTitle(includeYear: true) ?? Text("No filter"))
        .accessibilityIdentifier("global-search-date")
        .popover(isPresented: $showsDatePicker, arrowEdge: .top) {
            GlobalSearchDateFilterPresentation(dates: $dates) { showsDatePicker = false }
                .onDisappear { datePickerFocus.restore($isQueryFocused) }
        }
    }

    private func chip(
        _ title: LocalizedStringKey, icon: String, active: Bool = false, chevron: Bool = true
    ) -> some View {
        RoundChipLayout(isCircular: false) {
            HStack(spacing: 6) {
                Image(systemName: icon).accessibilityHidden(true)
                Text(title)
                if chevron {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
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
}

struct GlobalSearchAttachmentOptions: View {
    @Binding var selection: GlobalSearchFilter.Attachment?
    let onChoose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(GlobalSearchFilter.Attachment.allCases, id: \.self) { option in
                row(option.title, icon: option.icon, value: option)
            }
            Divider()
            row("No filter", icon: "xmark", value: nil)
        }
        .padding(8)
        .frame(minWidth: 180)
        .presentationCompactAdaptation(.popover)
    }

    private func row(
        _ title: LocalizedStringKey, icon: String, value: GlobalSearchFilter.Attachment?
    ) -> some View {
        let selected = selection == value
        return Button {
            selection = value
            onChoose()
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer(minLength: 12)
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct GlobalSearchDatePickerFocus {
    private var wasFocused = false

    mutating func suspend(_ focus: Binding<Bool>) {
        wasFocused = focus.wrappedValue
        focus.wrappedValue = false
    }

    mutating func restore(_ focus: Binding<Bool>) {
        if wasFocused {
            wasFocused = false
            focus.wrappedValue = true
        }
    }
}

/// Shared presentation so opening Date from either control has the same commit rules.
struct GlobalSearchDateFilterPresentation: View {
    @Binding var dates: GlobalSearchDateRange
    let onClose: () -> Void
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var draftDates: GlobalSearchDateRange
        @State private var sheetContentHeight: CGFloat = 460
    #endif

    init(dates: Binding<GlobalSearchDateRange>, onClose: @escaping () -> Void) {
        _dates = dates
        self.onClose = onClose
        #if os(iOS)
            _draftDates = State(initialValue: dates.wrappedValue)
        #endif
    }

    var body: some View {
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
                        Button("Cancel", systemImage: "xmark", action: onClose)
                            .labelStyle(.iconOnly)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") {
                            dates = draftDates
                            onClose()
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
