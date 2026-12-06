import SwiftUI

struct GlobalSearchFilters {
    private(set) var tokens: [GlobalSearchFilter] = []

    mutating func setSuggestion(_ suggestion: GlobalSearchSuggestion) {
        let token = GlobalSearchFilter.suggestion(suggestion)
        set(token, for: token.kind)
    }

    var attachment: GlobalSearchFilter.Attachment? {
        get {
            guard case .attachment(let value) = tokens.first(where: { $0.kind == .attachment })
            else { return nil }
            return value
        }
        set { set(newValue.map(GlobalSearchFilter.attachment), for: .attachment) }
    }

    var dates: GlobalSearchDateRange {
        get {
            guard case .date(let value) = tokens.first(where: { $0.kind == .date })
            else { return GlobalSearchDateRange() }
            return value
        }
        set { set(newValue.isEmpty ? nil : .date(newValue), for: .date) }
    }

    mutating func remove(_ kind: GlobalSearchFilter.Kind) {
        set(nil, for: kind)
    }

    private mutating func set(_ token: GlobalSearchFilter?, for kind: GlobalSearchFilter.Kind) {
        if let index = tokens.firstIndex(where: { $0.kind == kind }) {
            if let token { tokens[index] = token } else { tokens.remove(at: index) }
        } else if let token {
            tokens.append(token)
        }
    }
}

enum GlobalSearchFilter: Identifiable {
    enum Kind: String { case sender, conversation, attachment, date }

    enum Attachment: CaseIterable, Hashable {
        case link, image, video, file, voice

        var title: LocalizedStringKey {
            switch self {
            case .link: "Link"
            case .image: "Image"
            case .video: "Video"
            case .file: "File"
            case .voice: "Voice message"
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

    case suggestion(GlobalSearchSuggestion)
    case attachment(Attachment)
    case date(GlobalSearchDateRange)

    var id: Kind { kind }

    var kind: Kind {
        switch self {
        case .suggestion(let suggestion): suggestion.draftKind.tokenKind
        case .attachment: .attachment
        case .date: .date
        }
    }
}

extension GlobalSearchFilterDraft.Kind {
    var tokenKind: GlobalSearchFilter.Kind {
        switch self {
        case .sender: .sender
        case .conversation: .conversation
        }
    }

    var tokenTitle: LocalizedStringKey {
        switch self {
        case .sender: "search-token.from"
        case .conversation: "search-token.in"
        }
    }

    var icon: String {
        switch self {
        case .sender: "person"
        case .conversation: "bubble.left"
        }
    }
}

extension GlobalSearchDateRange {
    func filterTitle(includeYear: Bool = false) -> Text? {
        let compact = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let calendar = Calendar.current
        let year = calendar.component(.year, from: .now)
        func format(for day: Date) -> Date.FormatStyle {
            includeYear || calendar.component(.year, from: day) != year ? compact.year() : compact
        }
        return switch (from, to) {
        case (let from?, let to?):
            Text("\(from, format: format(for: from)) – \(to, format: format(for: to))")
        case (let from?, nil):
            includeYear
                ? Text("Starting \(from, format: format(for: from))")
                : Text("after \(from, format: format(for: from))")
        case (nil, let to?):
            includeYear
                ? Text("Through \(to, format: format(for: to))")
                : Text("before \(to, format: format(for: to))")
        case (nil, nil): nil
        }
    }
}
