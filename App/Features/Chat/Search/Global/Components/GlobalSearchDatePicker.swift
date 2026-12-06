import SwiftUI

struct GlobalSearchDateRange {
    enum Bound: CaseIterable, Hashable {
        case from, to

        var title: LocalizedStringKey {
            switch self {
            case .from: LocalizedStringKey("search-date.from")
            case .to: LocalizedStringKey("To")
            }
        }

        var opposite: Bound {
            self == .from ? .to : .from
        }
    }

    private(set) var from: Date?
    private(set) var to: Date?

    var isEmpty: Bool { from == nil && to == nil }

    subscript(bound: Bound) -> Date? {
        bound == .from ? from : to
    }

    func allows(_ day: Date, for _: Bound, through today: Date) -> Bool {
        day <= today
    }

    mutating func select(_ day: Date, for bound: Bound, through today: Date) {
        guard allows(day, for: bound, through: today) else { return }
        switch bound {
        case .from:
            from = day
            if let to, day > to { self.to = nil }
        case .to:
            to = day
            if let from, day < from { self.from = nil }
        }
    }

    mutating func clear(_ bound: Bound) {
        switch bound {
        case .from: from = nil
        case .to: to = nil
        }
    }

    func containsInClosedRange(_ day: Date) -> Bool {
        guard let from, let to else { return false }
        return from <= day && day <= to
    }
}

struct GlobalSearchDatePicker: View {
    enum PresentationStyle {
        case sheet
        case popover
    }

    @Binding var range: GlobalSearchDateRange
    let style: PresentationStyle

    @State private var editing: GlobalSearchDateRange.Bound?
    @State private var month: Date?
    @State private var showsMonthYearPicker = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var environmentCalendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    init(range: Binding<GlobalSearchDateRange>, style: PresentationStyle = .sheet) {
        self._range = range
        self.style = style
        let current = range.wrappedValue
        let initialEditing: GlobalSearchDateRange.Bound =
            (current.from != nil || current.to != nil) ? .to : .from
        self._editing = State(initialValue: initialEditing)
        self._month = State(initialValue: current[initialEditing] ?? current.from ?? current.to)
    }

    private var calendar: Calendar {
        var calendar = environmentCalendar
        calendar.locale = locale
        calendar.timeZone = timeZone
        return calendar
    }

    var body: some View {
        let calendar = calendar
        let today = calendar.startOfDay(for: .now)
        VStack(alignment: .leading, spacing: style == .sheet ? 14 : 10) {
            if style == .sheet {
                pickerContent(today: today, calendar: calendar)
                    .background(
                        sheetCardBackground,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                pickerContent(today: today, calendar: calendar)
            }

            footer
        }
    }

    @ViewBuilder
    private func pickerContent(today: Date, calendar: Calendar) -> some View {
        let horizontalInset: CGFloat = style == .sheet ? 16 : 0
        VStack(spacing: 0) {
            ForEach(GlobalSearchDateRange.Bound.allCases, id: \.self) { bound in
                if bound == .to {
                    Divider()
                        .padding(.horizontal, horizontalInset)
                }
                boundRow(bound, today: today)
                    .padding(.horizontal, horizontalInset)
                if editing == bound,
                    let interval = calendar.dateInterval(of: .month, for: month ?? today)
                {
                    Divider()
                        .padding(.horizontal, horizontalInset)
                    calendarSection(interval, for: bound, today: today, calendar: calendar)
                        .padding(.horizontal, horizontalInset)
                        .padding(.vertical, style == .sheet ? 12 : 10)
                }
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        #if os(macOS)
            VStack(spacing: 10) {
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    Text("Applies as you pick · Esc closes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if !range.isEmpty {
                        Button("Clear") {
                            animateChange { range = GlobalSearchDateRange() }
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        #else
            Text("Leave From or To empty to search before or after a date.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 8)
        #endif
    }

    private var sheetCardBackground: some ShapeStyle {
        #if os(iOS)
            Color(uiColor: .secondarySystemGroupedBackground)
        #else
            Color.primary.opacity(0.05)
        #endif
    }

    private func boundRow(_ bound: GlobalSearchDateRange.Bound, today: Date) -> some View {
        let isEditing = editing == bound
        let hasDate = range[bound] != nil
        return HStack(spacing: 6) {
            Button {
                animateChange {
                    if editing == bound {
                        editing = nil
                        showsMonthYearPicker = false
                    } else {
                        month = range[bound] ?? range[bound.opposite] ?? today
                        editing = bound
                        showsMonthYearPicker = false
                    }
                }
            } label: {
                HStack {
                    Text(bound.title)
                        .font(style == .sheet ? .body : .callout)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Group {
                        if let day = range[bound] {
                            Text(day, format: .dateTime.month(.abbreviated).day().year())
                        } else {
                            Text("Choose date")
                        }
                    }
                    .font(style == .sheet ? .body : .callout)
                    .foregroundStyle(
                        isEditing
                            ? Color.accentColor
                            : hasDate ? Color.primary : Color.secondary
                    )
                    .padding(.horizontal, style == .sheet ? 12 : 10)
                    .padding(.vertical, style == .sheet ? 6 : 4)
                    .background(
                        isEditing ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
                .frame(minHeight: style == .sheet ? 50 : 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isEditing ? .isSelected : [])
            .accessibilityIdentifier(bound == .from ? "search-date-from" : "search-date-to")

            if !range.isEmpty {
                Button {
                    animateChange { range.clear(bound) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: style == .sheet ? 44 : 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hasDate ? 1 : 0)
                .allowsHitTesting(hasDate)
                .accessibilityHidden(!hasDate)
                .accessibilityLabel(bound == .from ? "Clear start date" : "Clear end date")
            }
        }
    }

    private func calendarSection(
        _ interval: DateInterval, for bound: GlobalSearchDateRange.Bound, today: Date,
        calendar: Calendar
    ) -> some View {
        VStack(spacing: style == .sheet ? 8 : 6) {
            HStack(spacing: 8) {
                Button {
                    animateChange { showsMonthYearPicker.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(interval.start, format: .dateTime.month(.wide).year())
                            .font(style == .sheet ? .title3.weight(.semibold) : .headline)
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                            .rotationEffect(.degrees(showsMonthYearPicker ? 90 : 0))
                    }
                    .frame(minHeight: style == .sheet ? 36 : 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose month and year")
                .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 0)

                if !showsMonthYearPicker {
                    monthButton(-1, from: interval.start, disabled: false, calendar: calendar)
                    monthButton(
                        1, from: interval.start, disabled: interval.end > today, calendar: calendar)
                }
            }

            if showsMonthYearPicker {
                monthYearGrid(for: interval.start, today: today, calendar: calendar)
            } else {
                monthGrid(interval, for: bound, today: today, calendar: calendar)
            }
        }
    }

    private func monthYearGrid(for monthStart: Date, today: Date, calendar: Calendar) -> some View {
        let displayedYear = calendar.component(.year, from: monthStart)
        let displayedMonth = calendar.component(.month, from: monthStart)
        let currentYear = calendar.component(.year, from: today)
        let currentMonth = calendar.component(.month, from: today)
        let months = calendar.shortStandaloneMonthSymbols
        let buttonSize: CGFloat = style == .sheet ? 36 : 28

        return VStack(spacing: 10) {
            HStack {
                Button {
                    shiftYear(-1, from: monthStart, today: today, calendar: calendar)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous year")

                Spacer()
                Text(monthStart, format: .dateTime.year())
                    .font(
                        (style == .sheet ? Font.headline : Font.subheadline.weight(.semibold))
                            .monospacedDigit())
                Spacer()

                let nextDisabled = displayedYear >= currentYear
                Button {
                    shiftYear(1, from: monthStart, today: today, calendar: calendar)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(
                            nextDisabled ? Color.secondary.opacity(0.4) : Color.accentColor
                        )
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(nextDisabled)
                .accessibilityLabel("Next year")
            }

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3),
                spacing: 8
            ) {
                ForEach(0..<months.count, id: \.self) { index in
                    let monthNumber = index + 1
                    let isDisabled =
                        displayedYear > currentYear
                        || (displayedYear == currentYear && monthNumber > currentMonth)
                    let isCurrentSelection = monthNumber == displayedMonth
                    Button {
                        selectMonth(monthNumber, year: displayedYear, calendar: calendar)
                    } label: {
                        Text(verbatim: months[index])
                            .font(
                                style == .sheet
                                    ? .callout.weight(.medium) : .subheadline.weight(.medium)
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, style == .sheet ? 10 : 7)
                            .foregroundStyle(
                                isCurrentSelection
                                    ? Color.white
                                    : isDisabled ? Color.secondary.opacity(0.45) : Color.primary
                            )
                            .background(
                                isCurrentSelection
                                    ? Color.accentColor
                                    : Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isDisabled)
                    .accessibilityAddTraits(isCurrentSelection ? .isSelected : [])
                }
            }
        }
    }

    private func monthGrid(
        _ interval: DateInterval, for bound: GlobalSearchDateRange.Bound, today: Date,
        calendar: Calendar
    ) -> some View {
        let firstWeekday = calendar.firstWeekday
        let weekdayOffset =
            (calendar.component(.weekday, from: interval.start) - firstWeekday + 7) % 7
        let monthLength = calendar.range(of: .day, in: .month, for: interval.start)?.count ?? 0
        let cellCount = (weekdayOffset + monthLength + 6) / 7 * 7
        let weekdays = calendar.shortStandaloneWeekdaySymbols
        return LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 0), count: 7),
            spacing: style == .sheet ? 4 : 2
        ) {
            ForEach(0..<7, id: \.self) { index in
                Text(verbatim: weekdays[(firstWeekday - 1 + index) % 7])
                    .textCase(.uppercase)
                    .font((style == .sheet ? Font.caption : Font.caption2).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityHidden(true)
                    .padding(.vertical, style == .sheet ? 6 : 4)
            }
            ForEach(0..<cellCount, id: \.self) { index in
                if let rawDay = calendar.date(
                    byAdding: .day, value: index - weekdayOffset, to: interval.start)
                {
                    let day = calendar.startOfDay(for: rawDay)
                    dayButton(
                        day, for: bound, today: today,
                        inMonth: day >= interval.start && day < interval.end)
                }
            }
        }
    }

    private func monthButton(
        _ step: Int, from month: Date, disabled: Bool, calendar: Calendar
    ) -> some View {
        let size: CGFloat = style == .sheet ? 36 : 28
        return Button {
            animateChange {
                self.month = calendar.date(byAdding: .month, value: step, to: month)
            }
        } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.body.weight(.semibold))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.accentColor)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(step < 0 ? "Previous month" : "Next month")
    }

    private func dayButton(
        _ day: Date, for bound: GlobalSearchDateRange.Bound, today: Date, inMonth: Bool
    ) -> some View {
        let circleDiameter: CGFloat = style == .sheet ? 36 : 30
        let cellHeight: CGFloat = style == .sheet ? 42 : 34
        let isActiveBound = inMonth && day == range[bound]
        let isOtherBound = inMonth && day == range[bound.opposite] && !isActiveBound
        let isToday = inMonth && day == today
        let isEnabled = inMonth && range.allows(day, for: bound, through: today)

        let hasRangeBand: Bool = {
            guard let from = range.from, let to = range.to else { return false }
            return from < to
        }()
        let inBand = hasRangeBand && range.containsInClosedRange(day)
        let isStart = day == range.from
        let isEnd = day == range.to

        let textColor: Color =
            isActiveBound
            ? .white
            : isOtherBound
                ? .accentColor
                : !isEnabled
                    ? .secondary.opacity(0.45)
                    : isToday ? .red : .primary

        return Button {
            animateChange {
                range.select(day, for: bound, through: today)
                if bound == .from {
                    editing = .to
                    showsMonthYearPicker = false
                }
            }
        } label: {
            ZStack {
                rangeBand(
                    inBand: inBand, isStart: isStart, isEnd: isEnd, height: circleDiameter
                )
                .overlay {
                    if isActiveBound || isOtherBound {
                        Circle()
                            .frame(width: circleDiameter, height: circleDiameter)
                            .blendMode(.destinationOut)
                    }
                }
                .compositingGroup()

                if isActiveBound {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: circleDiameter, height: circleDiameter)
                } else if isOtherBound {
                    Circle()
                        .fill(Color.accentColor.opacity(0.20))
                        .overlay {
                            Circle()
                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                        }
                        .frame(width: circleDiameter, height: circleDiameter)
                }

                Text(day, format: .dateTime.day())
                    .font(style == .sheet ? .title3 : .callout)
                    .monospacedDigit()
                    .fontWeight(isActiveBound || isOtherBound || isToday ? .semibold : .regular)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .foregroundStyle(textColor)
                    .frame(width: circleDiameter, height: circleDiameter)
            }
            .frame(maxWidth: .infinity, minHeight: cellHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(Text(day, format: .dateTime.weekday(.wide).month(.wide).day().year()))
        .accessibilityAddTraits(isActiveBound || isOtherBound ? .isSelected : [])
    }

    @ViewBuilder
    private func rangeBand(
        inBand: Bool, isStart: Bool, isEnd: Bool, height: CGFloat
    ) -> some View {
        let bandColor = Color.accentColor.opacity(0.15)
        if inBand {
            Group {
                if isStart {
                    HStack(spacing: 0) {
                        Color.clear
                        bandColor
                    }
                } else if isEnd {
                    HStack(spacing: 0) {
                        bandColor
                        Color.clear
                    }
                } else {
                    bandColor
                }
            }
            .frame(height: height)
        }
    }

    private func shiftYear(
        _ step: Int, from monthStart: Date, today: Date, calendar: Calendar
    ) {
        let targetYear = calendar.component(.year, from: monthStart) + step
        let currentYear = calendar.component(.year, from: today)
        guard targetYear <= currentYear else { return }
        let currentMonth = calendar.component(.month, from: today)
        var targetMonth = calendar.component(.month, from: monthStart)
        if targetYear == currentYear && targetMonth > currentMonth {
            targetMonth = currentMonth
        }
        guard
            let next = calendar.date(
                from: DateComponents(year: targetYear, month: targetMonth, day: 1))
        else { return }
        animateChange {
            self.month = next
        }
    }

    private func selectMonth(_ monthNumber: Int, year: Int, calendar: Calendar) {
        guard
            let next = calendar.date(from: DateComponents(year: year, month: monthNumber, day: 1))
        else { return }
        animateChange {
            self.month = next
            self.showsMonthYearPicker = false
        }
    }

    private func animateChange(_ body: () -> Void) {
        if reduceMotion {
            body()
        } else {
            withAnimation(.snappy(duration: 0.25), body)
        }
    }
}
