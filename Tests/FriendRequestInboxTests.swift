import ChahuaAPI
import Combine
import Foundation
import XCTest

@testable import chahua_apple

@MainActor
final class FriendRequestInboxTests: XCTestCase {
    func testFiltersPendingIncomingUsingExplicitDirectionAndPreservesServerOrder() async throws {
        let operations = InboxOperations()
        let inbox = makeInbox(operations)
        inbox.setAccount(1)
        let payload = try response([
            request(id: "9", direction: "incoming", toUID: 99),
            request(id: "2"),
            request(id: "outgoing", direction: "outgoing"),
            request(id: "other-recipient", toUID: 2),
            request(id: "accepted", status: "accepted", direction: "incoming"),
            request(id: "rejected", status: "rejected", direction: "incoming"),
            request(id: "archived", status: "archived", direction: "incoming"),
            request(id: "8", direction: "incoming"),
        ])

        let load = Task { await inbox.load() }
        await operations.waitForReads(1)
        operations.finishRead(0, with: .success(payload))
        await load.value

        XCTAssertEqual(inbox.requests.map(\.id), ["9", "2", "8"])
        XCTAssertFalse(inbox.isLoading)
        XCTAssertNil(inbox.error)
        XCTAssertTrue(inbox.busyIDs.isEmpty)
    }

    func testLoadsShareOneAccountSnapshotAndInvalidationStaysLazyUntilActivation() async throws {
        let operations = InboxOperations()
        let inbox = makeInbox(operations)
        let row = try request(id: "pending")
        await inbox.load()
        await inbox.refresh()
        await inbox.decide(row, .accept)
        inbox.invalidate()
        XCTAssertEqual(operations.readCount, 0)
        XCTAssertTrue(operations.decisions.isEmpty)

        inbox.setAccount(1)
        inbox.invalidate()
        XCTAssertEqual(operations.readCount, 0)
        let first = Task { await inbox.load() }
        await operations.waitForReads(1)
        let second = Task { await inbox.load() }
        let third = Task { await inbox.load() }
        XCTAssertTrue(inbox.isLoading)
        operations.finishRead(0, with: .success(try response([row])))
        await first.value
        await second.value
        await third.value
        await inbox.load()
        inbox.setAccount(1)
        await inbox.load()
        XCTAssertEqual(operations.readCount, 1)
        XCTAssertEqual(inbox.requests.map(\.id), [row.id])

        inbox.invalidate()
        inbox.invalidate()
        await operations.waitForReads(2)
        let joined = Task { await inbox.load() }
        operations.finishRead(1, with: .success(try response([])))
        await joined.value
        XCTAssertEqual(operations.readCount, 2)
        XCTAssertTrue(inbox.requests.isEmpty)

        let refresh = Task { await inbox.refresh() }
        await operations.waitForReads(3)
        operations.finishRead(2, with: .success(try response([row])))
        await refresh.value
        XCTAssertEqual(inbox.requests.map(\.id), [row.id])
        XCTAssertFalse(inbox.isLoading)
    }

    func testReceivedAndResolvedInvalidationsDuringHeldReadsRequireFreshSnapshots() async throws {
        let operations = InboxOperations()
        let inbox = makeInbox(operations)
        inbox.setAccount(1)
        let load = Task { await inbox.load() }
        await operations.waitForReads(1)

        // Received and resolved events can both arrive before the first response.
        inbox.invalidate()
        inbox.invalidate()
        operations.finishRead(0, with: .success(try response([request(id: "obsolete")])))
        await operations.waitForReads(2)
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertTrue(inbox.isLoading)

        // An event during the follow-up read must not be consumed by the first retry.
        inbox.invalidate()
        operations.finishRead(1, with: .failure(InboxFailure.read))
        await operations.waitForReads(3)
        XCTAssertNil(inbox.error)
        operations.finishRead(2, with: .success(try response([request(id: "latest")])))
        await load.value

        XCTAssertEqual(operations.readCount, 3)
        XCTAssertEqual(inbox.requests.map(\.id), ["latest"])
        XCTAssertFalse(inbox.isLoading)
        XCTAssertNil(inbox.error)
    }

    func testEverySuccessfulDecisionRemovesImmediatelyEvenWhenRefreshFails() async throws {
        for decision in [FriendRequestDecision.accept, .reject, .archive] {
            let operations = InboxOperations()
            let inbox = makeInbox(operations)
            inbox.setAccount(1)
            let row = try request(id: decision.rawValue)
            await seed(inbox, operations: operations, rows: [row])

            let action = Task { await inbox.decide(row, decision) }
            await operations.waitForDecisions(1)
            XCTAssertEqual(inbox.busyIDs, [row.id])
            await inbox.decide(row, decision)
            XCTAssertEqual(operations.decisions.count, 1)
            XCTAssertEqual(operations.decisions.first?.id, row.id)
            XCTAssertEqual(operations.decisions.first?.decision, decision)

            operations.finishDecision(0, with: .success(()))
            await operations.waitForReads(2)
            XCTAssertTrue(inbox.requests.isEmpty)
            XCTAssertTrue(inbox.isLoading)
            operations.finishRead(1, with: .failure(InboxFailure.read))
            await action.value

            XCTAssertTrue(inbox.requests.isEmpty)
            XCTAssertTrue(inbox.busyIDs.isEmpty)
            XCTAssertFalse(inbox.isLoading)
            XCTAssertEqual(inbox.error, InboxFailure.read.localizedDescription)
            await inbox.decide(row, decision)
            XCTAssertEqual(operations.decisions.count, 1)
        }
    }

    func testWrapperInvalidationBeforeDecisionReturnsCannotRestoreDecidedRow() async throws {
        let operations = InboxOperations()
        let inbox = makeInbox(operations)
        inbox.setAccount(1)
        let row = try request(id: "decided")
        await seed(inbox, operations: operations, rows: [row])
        operations.afterDecision = { [weak inbox, weak operations] in
            inbox?.invalidate()
            await operations?.waitForReads(2)
        }

        let action = Task { await inbox.decide(row, .accept) }
        await operations.waitForDecisions(1)
        operations.finishDecision(0, with: .success(()))
        await operations.waitForReads(2)
        await waitForEmpty(inbox)
        XCTAssertTrue(inbox.requests.isEmpty)

        operations.finishRead(1, with: .success(try response([row])))
        await operations.waitForReads(3)
        XCTAssertTrue(inbox.requests.isEmpty)
        operations.finishRead(2, with: .failure(InboxFailure.read))
        await action.value

        XCTAssertEqual(operations.readCount, 3)
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertTrue(inbox.busyIDs.isEmpty)
        XCTAssertEqual(inbox.error, InboxFailure.read.localizedDescription)
    }

    func testFailedDecisionRefreshesAuthoritativeInboxAndPreservesActionError() async throws {
        for refreshFails in [false, true] {
            let operations = InboxOperations()
            let inbox = makeInbox(operations)
            inbox.setAccount(1)
            let row = try request(id: "conflict")
            await seed(inbox, operations: operations, rows: [row])

            let action = Task { await inbox.decide(row, .reject) }
            await operations.waitForDecisions(1)
            operations.finishDecision(0, with: .failure(InboxFailure.action))
            await operations.waitForReads(2)
            XCTAssertEqual(inbox.requests.map(\.id), [row.id])
            XCTAssertEqual(inbox.error, InboxFailure.action.localizedDescription)
            await inbox.decide(row, .archive)
            XCTAssertEqual(operations.decisions.count, 1)

            if refreshFails {
                operations.finishRead(1, with: .failure(InboxFailure.read))
            } else {
                operations.finishRead(1, with: .success(try response([])))
            }
            await action.value
            XCTAssertEqual(inbox.requests.map(\.id), refreshFails ? [row.id] : [])
            XCTAssertEqual(inbox.error, InboxFailure.action.localizedDescription)
            XCTAssertTrue(inbox.busyIDs.isEmpty)
            XCTAssertFalse(inbox.isLoading)

            // An explicit retry clears the prior action failure.
            let refresh = Task { await inbox.refresh() }
            await operations.waitForReads(3)
            XCTAssertNil(inbox.error)
            operations.finishRead(2, with: .success(try response([])))
            await refresh.value
            XCTAssertNil(inbox.error)
        }
    }

    func testDifferentRowsHaveIndependentBusyActions() async throws {
        let operations = InboxOperations()
        let inbox = makeInbox(operations)
        inbox.setAccount(1)
        let first = try request(id: "first")
        let second = try request(id: "second")
        await seed(inbox, operations: operations, rows: [first, second])

        let firstAction = Task { await inbox.decide(first, .accept) }
        await operations.waitForDecisions(1)
        let secondAction = Task { await inbox.decide(second, .archive) }
        await operations.waitForDecisions(2)
        XCTAssertEqual(inbox.busyIDs, [first.id, second.id])

        operations.finishDecision(0, with: .success(()))
        await operations.waitForReads(2)
        XCTAssertEqual(inbox.requests.map(\.id), [second.id])
        operations.finishDecision(1, with: .success(()))
        await waitForEmpty(inbox)
        operations.finishRead(1, with: .success(try response([first, second])))
        await operations.waitForReads(3)
        XCTAssertTrue(inbox.requests.isEmpty)
        operations.finishRead(2, with: .success(try response([])))
        await firstAction.value
        await secondAction.value

        XCTAssertTrue(inbox.busyIDs.isEmpty)
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertNil(inbox.error)
    }

    func testAccountSwitchFencesOldReadsAndDecisionsWithoutBlockingNewAccount() async throws {
        let operations = InboxOperations()
        let inbox = makeInbox(operations)
        inbox.setAccount(1)
        let oldRow = try request(id: "old-account")
        await seed(inbox, operations: operations, rows: [oldRow])
        let oldRead = Task { await inbox.refresh() }
        await operations.waitForReads(2)
        let oldAction = Task { await inbox.decide(oldRow, .accept) }
        await operations.waitForDecisions(1)

        inbox.setAccount(2)
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertTrue(inbox.busyIDs.isEmpty)
        XCTAssertFalse(inbox.isLoading)
        XCTAssertNil(inbox.error)
        let newRead = Task { await inbox.load() }
        await operations.waitForReads(3)
        operations.finishRead(1, with: .success(try response([oldRow])))
        operations.finishDecision(0, with: .failure(InboxFailure.action))
        await oldRead.value
        await oldAction.value
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertTrue(inbox.isLoading)
        XCTAssertTrue(inbox.busyIDs.isEmpty)
        XCTAssertNil(inbox.error)
        XCTAssertEqual(operations.readCount, 3)

        let newRow = try request(id: "new-account", toUID: 2)
        operations.finishRead(2, with: .success(try response([newRow])))
        await newRead.value
        XCTAssertEqual(inbox.requests.map(\.id), [newRow.id])
        inbox.setAccount(2)
        await inbox.load()
        XCTAssertEqual(operations.readCount, 3)
        XCTAssertEqual(inbox.requests.map(\.id), [newRow.id])
    }

    func testResetClearsStateAndFencesResultsEvenWhenSameAccountReturns() async throws {
        let operations = InboxOperations()
        let inbox = makeInbox(operations)
        inbox.setAccount(1)
        let oldRow = try request(id: "before-reset")
        await seed(inbox, operations: operations, rows: [oldRow])
        let oldRead = Task { await inbox.refresh() }
        await operations.waitForReads(2)
        let oldAction = Task { await inbox.decide(oldRow, .archive) }
        await operations.waitForDecisions(1)

        inbox.reset()
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertTrue(inbox.busyIDs.isEmpty)
        XCTAssertFalse(inbox.isLoading)
        XCTAssertNil(inbox.error)
        await inbox.load()
        await inbox.refresh()
        await inbox.decide(oldRow, .accept)
        inbox.invalidate()
        XCTAssertEqual(operations.readCount, 2)
        XCTAssertEqual(operations.decisions.count, 1)

        inbox.setAccount(1)
        let newRead = Task { await inbox.load() }
        await operations.waitForReads(3)
        operations.finishRead(1, with: .failure(InboxFailure.read))
        operations.finishDecision(0, with: .success(()))
        await oldRead.value
        await oldAction.value
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertTrue(inbox.isLoading)
        XCTAssertTrue(inbox.busyIDs.isEmpty)
        XCTAssertNil(inbox.error)
        XCTAssertEqual(operations.readCount, 3)

        operations.finishRead(2, with: .success(try response([request(id: "after-reset")])))
        await newRead.value
        XCTAssertEqual(inbox.requests.map(\.id), ["after-reset"])
        XCTAssertFalse(inbox.isLoading)
        inbox.setAccount(nil)
        XCTAssertTrue(inbox.requests.isEmpty)
        XCTAssertNil(inbox.error)
    }

    private func makeInbox(_ operations: InboxOperations) -> FriendRequestInbox {
        FriendRequestInbox(
            listRequests: { try await operations.list() },
            decideRequest: { id, decision in
                try await operations.decide(id, decision)
            })
    }

    private func seed(
        _ inbox: FriendRequestInbox, operations: InboxOperations, rows: [FriendRequest]
    ) async {
        let load = Task { await inbox.load() }
        await operations.waitForReads(1)
        do {
            operations.finishRead(0, with: .success(try response(rows)))
        } catch {
            operations.finishRead(0, with: .failure(error))
            XCTFail("Could not encode request response: \(error)")
        }
        await load.value
    }

    private func waitForEmpty(_ inbox: FriendRequestInbox) async {
        if inbox.requests.isEmpty { return }
        for await rows in inbox.$requests.values {
            if rows.isEmpty { return }
        }
    }

    private func request(
        id: String, status: String = "pending", direction: String? = nil, toUID: Int32 = 1
    ) throws -> FriendRequest {
        var object: [String: Any] = [
            "id": id, "from": ["uid": 3, "username": "Peer", "gender": 0],
            "to": ["uid": toUID, "username": "Recipient", "gender": 0],
            "createdAt": "2026-09-01T00:00:00Z", "status": status,
        ]
        object["direction"] = direction
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            FriendRequest.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func response(_ rows: [FriendRequest]) throws -> FriendRequestsResponse {
        try JSONDecoder().decode(
            FriendRequestsResponse.self, from: JSONEncoder().encode(["requests": rows]))
    }
}

private enum InboxFailure: LocalizedError {
    case read, action

    var errorDescription: String? {
        switch self {
        case .read: "Inbox refresh failed."
        case .action: "Request action failed."
        }
    }
}

@MainActor
private final class InboxOperations {
    private(set) var readCount = 0
    private(set) var decisions: [(id: String, decision: FriendRequestDecision)] = []
    var afterDecision: (@MainActor () async -> Void)?
    private var reads: [Int: CheckedContinuation<FriendRequestsResponse, Error>] = [:]
    private var actions: [Int: CheckedContinuation<Void, Error>] = [:]
    private var readObservers: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var actionObservers: [Int: [CheckedContinuation<Void, Never>]] = [:]

    func list() async throws -> FriendRequestsResponse {
        let index = readCount
        readCount += 1
        return try await withCheckedThrowingContinuation { continuation in
            reads[index] = continuation
            for count in readObservers.keys.filter({ $0 <= readCount }) {
                for observer in readObservers.removeValue(forKey: count) ?? [] {
                    observer.resume()
                }
            }
        }
    }

    func decide(_ id: String, _ decision: FriendRequestDecision) async throws {
        let index = decisions.count
        decisions.append((id, decision))
        try await withCheckedThrowingContinuation { continuation in
            actions[index] = continuation
            for count in actionObservers.keys.filter({ $0 <= decisions.count }) {
                for observer in actionObservers.removeValue(forKey: count) ?? [] {
                    observer.resume()
                }
            }
        }
        await afterDecision?()
    }

    func waitForReads(_ count: Int) async {
        if readCount >= count { return }
        await withCheckedContinuation { readObservers[count, default: []].append($0) }
    }

    func waitForDecisions(_ count: Int) async {
        if decisions.count >= count { return }
        await withCheckedContinuation { actionObservers[count, default: []].append($0) }
    }

    func finishRead(_ index: Int, with result: Result<FriendRequestsResponse, Error>) {
        reads.removeValue(forKey: index)?.resume(with: result)
    }

    func finishDecision(_ index: Int, with result: Result<Void, Error>) {
        actions.removeValue(forKey: index)?.resume(with: result)
    }
}
