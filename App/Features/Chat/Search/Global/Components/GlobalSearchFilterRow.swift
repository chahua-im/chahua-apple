import SwiftUI

struct GlobalSearchFilterRow: View {
    @Binding var attachment: GlobalSearchFilter.Attachment?
    @Binding var dates: GlobalSearchDateRange
    @State private var showsDatePicker = false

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
        .accessibilityValue(Text(attachment?.title ?? "No filter"))
        .accessibilityIdentifier("global-search-has")
    }

    private var dateButton: some View {
        Button {
            showsDatePicker = true
        } label: {
            chip("Date", icon: "calendar", active: !dates.isEmpty)
        }
        .buttonStyle(.plain)
        .accessibilityValue(dates.filterTitle(includeYear: true) ?? Text("No filter"))
        .accessibilityIdentifier("global-search-date")
        .popover(isPresented: $showsDatePicker, arrowEdge: .top) {
            GlobalSearchDateFilterPresentation(dates: $dates) { showsDatePicker = false }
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
