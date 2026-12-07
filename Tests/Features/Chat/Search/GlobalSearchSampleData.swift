import Foundation

@testable import chahua_apple

nonisolated enum GlobalSearchSampleData {
    static let recentQueries = [
        "Design Club", "mika", "Climbing Gym", "7KQ2PX", "leo.chen", "周末徒步队",
    ]

    static let catalog = GlobalSearchCatalog(
        chats: [
            .init(id: "c-design", name: "Design Club", kind: .group(memberCount: 24)),
            .init(id: "c-desmond", name: "Desmond", kind: .directMessage),
            .init(id: "c-desk", name: "Desk Setups", kind: .group(memberCount: 312)),
            .init(id: "c-mika", name: "Mika", kind: .directMessage),
            .init(id: "c-hike", name: "周末徒步队", kind: .group(memberCount: 18)),
        ],
        people: [
            .init(
                id: "p-desiree", name: "Desirée Park", handle: "desiree", relationship: .notFriend),
            .init(id: "p-desm", name: "Des Moore", handle: "desm", relationship: .requested),
            .init(id: "p-desmond", name: "Desmond", handle: "desmond", relationship: .friend),
            .init(id: "p-desta", name: "Desta Alemu", handle: "desta", relationship: .notFriend),
            .init(id: "p-mika", name: "Mika", handle: "mika", relationship: .friend),
        ],
        threads: [
            .init(
                id: "t-design", title: "Design review notes", chat: "Product Crit", replyCount: 14,
                author: "Leo"),
            .init(
                id: "t-desk", title: "Desk lamp recs", chat: "Night Owls", replyCount: 6,
                author: "Jun"),
        ],
        messages: [
            .init(
                id: "m-design", sender: "Mika", chat: "Design Club",
                text: "The new design tokens are ready to review", date: date(12, 1)),
            .init(
                id: "m-desktop", sender: "Leo", chat: "Product Crit",
                text: "Can someone check the desktop build before Friday?", date: date(11, 30)),
            .init(
                id: "m-describe", sender: "Jun", chat: "读书会",
                text: "We should describe the reading plan in the pinned note", date: date(11, 29)),
            .init(
                id: "m-desk", sender: "Sam", chat: "Climbing Gym",
                text: "Anyone want my old desk fan?", date: date(12, 2)),
            .init(
                id: "m-invite", sender: "Sam", chat: "Climbing Gym",
                text: "Here’s the invite for anyone new: 7KQ2PX", date: date(11, 28)),
            .init(
                id: "m-hike", sender: "Jun", chat: "周末徒步队",
                text: "周末一起去徒步吗？🥾", date: date(11, 27)),
        ]
    )

    private static func date(_ month: Int, _ day: Int) -> Date {
        DateComponents(
            calendar: Calendar(identifier: .gregorian), timeZone: .gmt,
            year: 2026, month: month, day: day, hour: 12
        ).date!
    }
}
