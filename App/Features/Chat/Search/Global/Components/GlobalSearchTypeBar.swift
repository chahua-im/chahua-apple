import SwiftUI

struct GlobalSearchTypeBar: View {
    @Binding var selection: GlobalSearchCategory
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tabs.fixedSize(horizontal: true, vertical: false)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) { tabs }
                    .scrollIndicators(.hidden)
                    .onChange(of: selection, initial: true) { old, new in
                        withAnimation(old == new ? nil : selectionAnimation) {
                            proxy.scrollTo(new)
                        }
                    }
            }
        }
        .modifier(ChatGlassSurface(shape: Capsule(style: .circular), clipsContent: false))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search categories")
        .accessibilityIdentifier("global-search-category-picker")
    }

    private var selectionAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.32)
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(GlobalSearchCategory.allCases) { category in
                let isSelected = category == selection
                Button {
                    selection = category
                } label: {
                    Text(category.title)
                        .font(.subheadline.weight(.semibold))
                        .fixedSize()
                        .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.76))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .frame(minHeight: CircularHeaderIcon.diameter - 4)
                        .anchorPreference(key: SelectedTabBounds.self, value: .bounds) {
                            isSelected ? $0 : nil
                        }
                        .contentShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .id(category)
            }
        }
        .padding(2)
        .overlayPreferenceValue(SelectedTabBounds.self) { bounds in
            GeometryReader { geometry in
                if let bounds {
                    SlidingGlassSelection(selection: selection, frame: geometry[bounds])
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private struct SelectedTabBounds: PreferenceKey {
        static let defaultValue: Anchor<CGRect>? = nil

        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            value = nextValue() ?? value
        }
    }
}

extension GlobalSearchCategory {
    var title: LocalizedStringKey {
        switch self {
        case .all: LocalizedStringKey("All")
        case .chats: LocalizedStringKey("global-search.category.chats")
        case .people: LocalizedStringKey("People")
        case .messages: LocalizedStringKey("Messages")
        }
    }
}
