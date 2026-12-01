#if os(iOS)
    import ChahuaAPI
    import ImageIO
    import Kingfisher
    import UIKit
    import XCTest

    @testable import chahua_apple

    @MainActor
    final class ConversationScreenshotRendererTests: XCTestCase {
        func testSelectedMessagesUseServerOrderAndRecomputeGroupingAndDates() throws {
            let first = try TimelineTestFixtures.message(id: 1, at: 0, minute: 1)
            let lastInGroup = try TimelineTestFixtures.message(id: 4, at: 0, minute: 2)
            let nextDay = try TimelineTestFixtures.message(id: 9, senderID: 2, at: 0, dayOffset: 1)
            var request = request(messages: [nextDay, lastInGroup, first])
            request.readMessageIDs = [MessageID(4), MessageID(9)]
            let plan = try ConversationScreenshotRenderer.makePlan(request)
            let messages = plan.rows.compactMap { prepared -> TimelineMessageRow? in
                guard case .message(let message) = prepared.row else { return nil }
                return message
            }
            XCTAssertEqual(
                messages.map(\.entry.serverID), [MessageID(1), MessageID(4), MessageID(9)])
            XCTAssertEqual(messages.map(\.groupPosition), [.first, .last, .single])
            XCTAssertEqual(messages.map(\.isRead), [false, true, false])
            XCTAssertEqual(
                plan.rows.filter { if case .dateSeparator = $0.row { true } else { false } }.count,
                2)
            XCTAssertFalse(
                plan.rows.contains { if case .unreadSeparator = $0.row { true } else { false } })
            XCTAssertEqual(
                plan.rows.compactMap(\.presentation.metadata).map(\.time),
                ["00:01", "00:02", "00:00"])
        }

        func testGapCountsUseLoadedServerOrderNotSnowflakeDistances() throws {
            let first = try TimelineTestFixtures.message(id: 10, at: 0)
            let omitted = try TimelineTestFixtures.message(id: 800, at: 1)
            let last = try TimelineTestFixtures.message(id: 9_000_000, at: 2)
            XCTAssertEqual(
                ConversationScreenshotGap.between(
                    selected: [last, first], loaded: [last, omitted, first, omitted]),
                [last.id: .known(1)])
            XCTAssertEqual(
                ConversationScreenshotGap.between(
                    selected: [last, omitted, first], loaded: [last, omitted, first]),
                [:])
        }

        func testMissingLoadedEndpointsOnlyProduceUnknownGapsWithEvidence() throws {
            let first = try TimelineTestFixtures.message(id: 1, at: 0)
            let omitted = try TimelineTestFixtures.message(id: 20, at: 1)
            let last = try TimelineTestFixtures.message(id: 90, at: 2)
            for loaded in [[omitted, last], [first, omitted], [omitted]] {
                XCTAssertEqual(
                    ConversationScreenshotGap.between(
                        selected: [last, first], loaded: loaded),
                    [last.id: .unknown])
            }
            for loaded in [[], [first], [last], [first, last]] {
                XCTAssertTrue(
                    ConversationScreenshotGap.between(
                        selected: [first, last], loaded: loaded
                    ).isEmpty)
            }
            XCTAssertTrue(
                ConversationScreenshotGap.between(selected: [first], loaded: [omitted]).isEmpty)
        }

        func testGapsBreakSenderRunsWithoutDuplicatingDatesOrLosingReadState() throws {
            let first = try TimelineTestFixtures.message(id: 1, at: 0, minute: 1)
            let next = try TimelineTestFixtures.message(id: 4, at: 0, minute: 2)
            let last = try TimelineTestFixtures.message(id: 5, at: 0, minute: 3)
            var request = request(messages: [last, next, first])
            request.gapsBeforeMessages = [next.id: .known(2)]
            request.readMessageIDs = [last.id]
            let plan = try ConversationScreenshotRenderer.makePlan(request)
            let messages = plan.rows.compactMap { prepared -> TimelineMessageRow? in
                guard case .message(let row) = prepared.row else { return nil }
                return row
            }
            XCTAssertEqual(messages.map(\.groupPosition), [.single, .first, .last])
            XCTAssertEqual(messages.map(\.showsSenderName), [true, true, false])
            XCTAssertEqual(messages.map(\.isRead), [false, false, true])
            XCTAssertEqual(
                plan.rows.compactMap(\.presentation.metadata).map(\.time),
                ["00:01", "00:02", "00:03"])
            XCTAssertEqual(
                plan.rows.filter { if case .dateSeparator = $0.row { true } else { false } }.count,
                1)
            XCTAssertEqual(
                plan.gapsBeforeRows[2]?.text, ConversationScreenshotGap.known(2).label(for: request)
            )
            XCTAssertEqual(plan.gapsBeforeRows.count, 1)
        }

        func testGapPrecedesNewDayAndAddsItsFullMeasuredPixelHeight() throws {
            let first = try TimelineTestFixtures.message(id: 1, at: 0)
            let next = try TimelineTestFixtures.message(id: 9, at: 0, dayOffset: 1)
            var request = request(messages: [next, first])
            let uninterrupted = try ConversationScreenshotRenderer.makePlan(request)
            request.gapsBeforeMessages = [next.id: .unknown]
            let plan = try ConversationScreenshotRenderer.makePlan(request)
            let gap = try XCTUnwrap(plan.gapsBeforeRows[2])
            XCTAssertEqual(gap.text, ConversationScreenshotGap.unknown.label(for: request))
            XCTAssertGreaterThan(gap.height, gap.labelSize.height)
            XCTAssertEqual(
                plan.pixelSize.height,
                uninterrupted.pixelSize.height + gap.height * ConversationScreenshotRenderer.scale)
            XCTAssertEqual(plan.pixelSize.width, 780)
            guard case .dateSeparator = plan.rows[2].row else {
                return XCTFail("The omission must appear before the next day's date separator")
            }
            XCTAssertEqual(plan.rows.map(\.row), uninterrupted.rows.map(\.row))
        }

        func testHeaderMeasuresLocalizedDateAndCountSummaryWithoutClipping() throws {
            let first = try TimelineTestFixtures.message(id: 1, at: 0)
            let last = try TimelineTestFixtures.message(id: 2, at: 0, dayOffset: 1)
            let request = request(
                messages: [last, first], title: String(repeating: "Transcript ", count: 10))
            XCTAssertEqual(
                request.messageCountText,
                String(
                    format: AppLanguage.localized("%lld messages", language: .english),
                    locale: request.locale, Int64(2)))
            XCTAssertTrue(request.dateRangeText.contains("2026"))
            XCTAssertEqual(
                request.transcriptSummary,
                request.dateRangeText + " · " + request.messageCountText)
            let plan = try ConversationScreenshotRenderer.makePlan(request)
            let header = ConversationScreenshotHeaderView(request: request, mediaContext: nil)
            defer { header.clear() }
            header.frame = CGRect(x: 0, y: 0, width: 390, height: plan.headerHeight)
            header.layoutIfNeeded()
            let labels = header.subviews.compactMap { $0 as? UILabel }
            XCTAssertEqual(labels.map(\.text), [request.title, request.transcriptSummary])
            XCTAssertGreaterThan(
                plan.headerHeight,
                ConversationScreenshotHeaderView.height(for: self.request(messages: [first, last])))
            for label in labels {
                XCTAssertEqual(label.numberOfLines, 0)
                XCTAssertTrue(header.bounds.contains(label.frame))
                XCTAssertGreaterThanOrEqual(
                    label.frame.height, label.sizeThatFits(label.frame.size).height - 0.5)
            }
            let rule = try XCTUnwrap(header.subviews.first { $0.frame.height == 0.5 })
            XCTAssertEqual(rule.frame.maxY, header.bounds.maxY)
        }

        func testSummaryCapturesLanguageLocaleAndTimeZone() throws {
            let defaults = UserDefaults.standard
            let previousLanguage = defaults.object(forKey: AppLanguage.storageKey)
            defaults.set(AppLanguage.english.rawValue, forKey: AppLanguage.storageKey)
            defer {
                if let previousLanguage {
                    defaults.set(previousLanguage, forKey: AppLanguage.storageKey)
                } else {
                    defaults.removeObject(forKey: AppLanguage.storageKey)
                }
            }
            let message = try TimelineTestFixtures.message(id: 1, at: 0)
            let request = request(
                messages: [message], language: "zh-Hans", locale: Locale(identifier: "zh_Hans_CN"),
                timeZone: TimeZone(secondsFromGMT: -3_600)!)
            XCTAssertEqual(
                request.messageCountText,
                AppLanguage.localized("1 message", language: .simplifiedChinese))
            XCTAssertNotEqual(request.messageCountText, AppLanguage.localized("1 message"))
            XCTAssertTrue(request.dateRangeText.contains("2026"))
            XCTAssertTrue(request.dateRangeText.contains("8"))
            XCTAssertTrue(request.dateRangeText.contains("31"))
            let known = ConversationScreenshotGap.known(3).label(for: request)
            XCTAssertEqual(
                known,
                String(
                    format: AppLanguage.localized(
                        "%lld messages not included", language: .simplifiedChinese),
                    locale: request.locale, Int64(3)))
            XCTAssertTrue(known.contains("3"))
            XCTAssertEqual(
                ConversationScreenshotGap.known(1).label(for: request),
                AppLanguage.localized("1 message not included", language: .simplifiedChinese))
            XCTAssertEqual(
                ConversationScreenshotGap.unknown.label(for: request),
                AppLanguage.localized("Messages not included", language: .simplifiedChinese))
            let capturedSystem = self.request(
                messages: [message], language: "system", locale: request.locale,
                timeZone: request.timeZone)
            XCTAssertEqual(capturedSystem.messageCountText, request.messageCountText)
        }

        func testGapHeightLimitRejectsBeforeRequestingHeaderMedia() async throws {
            let sample = try [
                TimelineTestFixtures.message(id: 1, senderID: 1, at: 0),
                TimelineTestFixtures.message(id: 2, senderID: 2, at: 1),
            ]
            let samplePlan = try ConversationScreenshotRenderer.makePlan(request(messages: sample))
            let pairHeight = samplePlan.rows.reduce(CGFloat.zero) { height, prepared in
                guard case .message = prepared.row else { return height }
                return height + ceil(prepared.layout.size.height * 2) / 2
            }
            let dateHeight = samplePlan.rows.reduce(CGFloat.zero) { height, prepared in
                guard case .dateSeparator = prepared.row else { return height }
                return height + ceil(prepared.layout.size.height * 2) / 2
            }
            let pairCount = Int(
                (CGFloat(ConversationScreenshotRenderer.maximumPixelHeight) / 2
                    - samplePlan.headerHeight - dateHeight - 8) / pairHeight)
            let messages = try (0..<(pairCount * 2)).map { index in
                try TimelineTestFixtures.message(
                    id: UInt64(index + 1), senderID: Int32(index % 2 + 1),
                    at: index % 60, text: "message 1")
            }
            XCTAssertNoThrow(
                try ConversationScreenshotRenderer.makePlan(request(messages: messages)))
            let fixture = MediaImageFixture(data: Data(), suspended: true)
            try await withMediaContext(fixture) { context in
                var request = self.request(
                    messages: messages, avatarURL: fixture.url.absoluteString)
                request.gapsBeforeMessages = Dictionary(
                    uniqueKeysWithValues: messages.dropFirst().map { ($0.id, .unknown) })
                do {
                    let result = try await ConversationScreenshotRenderer.render(
                        request, mediaContext: context)
                    result.removeTemporaryFile()
                    XCTFail("Gap labels must be included in the same pre-media height limit")
                } catch {
                    guard case .oversized? = error as? ConversationScreenshotError else {
                        return XCTFail("Expected the explicit size-limit error, received \(error)")
                    }
                }
                XCTAssertEqual(fixture.requestCount, 0)
            }
        }

        func testGapLabelsArePaintedInBothCapturedAppearances() async throws {
            let messages = try [
                TimelineTestFixtures.message(id: 1, senderID: 2, at: 0),
                TimelineTestFixtures.message(id: 3, senderID: 1, at: 1),
            ]
            for isDark in [false, true] {
                var request = request(messages: messages, isDark: isDark)
                request.gapsBeforeMessages = [MessageID(3): isDark ? .unknown : .known(1)]
                let plan = try ConversationScreenshotRenderer.makePlan(request)
                let entry = try XCTUnwrap(plan.gapsBeforeRows.first)
                let result = try await ConversationScreenshotRenderer.render(
                    request, mediaContext: nil)
                defer { result.removeTemporaryFile() }
                let source = try XCTUnwrap(CGImageSourceCreateWithURL(result.fileURL as CFURL, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                let offset = plan.rows.prefix(entry.key).reduce(plan.headerHeight) {
                    $0 + ceil($1.layout.size.height * 2) / 2
                }
                let gap = entry.value
                let region = CGRect(
                    x: 390 - gap.labelSize.width, y: (offset + 8) * 2,
                    width: gap.labelSize.width * 2, height: gap.labelSize.height * 2)
                let label = try XCTUnwrap(image.cropping(to: region.integral))
                var rgba = [UInt8](repeating: 0, count: label.width * label.height * 4)
                try rgba.withUnsafeMutableBytes { buffer in
                    let context = try XCTUnwrap(
                        CGContext(
                            data: buffer.baseAddress, width: label.width, height: label.height,
                            bitsPerComponent: 8, bytesPerRow: label.width * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(
                        label, in: CGRect(x: 0, y: 0, width: label.width, height: label.height))
                }
                let reds = stride(from: 0, to: rgba.count, by: 4).map { Int(rgba[$0]) }
                XCTAssertGreaterThan(
                    try XCTUnwrap(reds.max()) - XCTUnwrap(reds.min()), 20,
                    "The omission label must be painted, not just included in measured height")
            }
        }

        func testCaptureWritesPNGWithoutWindowOrMediaContextAndOwnsItsTemporaryDirectory()
            async throws
        {
            var request = request(messages: [
                try TimelineTestFixtures.message(
                    id: 1, senderID: 2, at: 0, text: "Offscreen transcript"),
                try TimelineTestFixtures.message(id: 2, at: 1, type: .audio),
            ])
            request.gapsBeforeMessages = [MessageID(2): .known(3)]
            let plan = try ConversationScreenshotRenderer.makePlan(request)
            let expectedSize = plan.pixelSize
            let result = try await ConversationScreenshotRenderer.render(request, mediaContext: nil)
            defer { result.removeTemporaryFile() }
            XCTAssertEqual(result.pixelSize, expectedSize)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(result.fileURL as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), 1)
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 780)
            XCTAssertEqual(image.height, Int(expectedSize.height))
            let firstMessageIndex = try XCTUnwrap(
                plan.rows.firstIndex {
                    if case .message = $0.row { true } else { false }
                })
            let firstMessage = plan.rows[firstMessageIndex]
            let text = try XCTUnwrap(firstMessage.layout.frames[.text])
            let offset =
                plan.headerHeight
                + plan.rows.prefix(firstMessageIndex).reduce(0) {
                    $0 + ceil($1.layout.size.height * 2) / 2
                }
                + plan.gapsBeforeRows.filter { $0.key <= firstMessageIndex }.values.reduce(0) {
                    $0 + $1.height
                }
            let body = CGRect(
                x: text.minX * 2, y: (offset + text.minY) * 2,
                width: text.width, height: text.height * 2)
            let pixels = try XCTUnwrap(image.cropping(to: body))
            var rgba = [UInt8](repeating: 0, count: pixels.width * pixels.height * 4)
            try rgba.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(
                    CGContext(
                        data: buffer.baseAddress, width: pixels.width, height: pixels.height,
                        bitsPerComponent: 8, bytesPerRow: pixels.width * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(
                    pixels,
                    in: CGRect(
                        x: 0, y: 0, width: pixels.width, height: pixels.height))
            }
            let visibleInk = stride(from: 0, to: rgba.count, by: 4).filter {
                rgba[$0] < 100 && rgba[$0 + 1] < 100 && rgba[$0 + 2] < 100
            }.count
            XCTAssertGreaterThan(
                visibleInk, 20, "The exported message body must contain painted text")
            let directory = result.fileURL.deletingLastPathComponent()
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
            result.removeTemporaryFile()
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }

        func testOversizedCaptureRejectsBeforeRequestingHeaderMedia() async throws {
            let fixture = MediaImageFixture(data: Data(), suspended: true)
            try await withMediaContext(fixture) { context in
                let message = try TimelineTestFixtures.message(
                    id: 1, at: 0, fields: ["message": String(repeating: "Line\n", count: 500)])
                do {
                    _ = try await ConversationScreenshotRenderer.render(
                        request(messages: [message], avatarURL: fixture.url.absoluteString),
                        mediaContext: context)
                    XCTFail("An oversized selection must not produce a partial PNG")
                } catch {
                    guard case .oversized? = error as? ConversationScreenshotError else {
                        return XCTFail("Expected the explicit size-limit error, received \(error)")
                    }
                }
                XCTAssertEqual(fixture.requestCount, 0)
            }
        }

        func testFailedHeaderImageDoesNotProduceSuccessfulPNG() async throws {
            let fixture = MediaImageFixture(data: Data())
            fixture.fail(with: .cannotFindHost)
            try await withMediaContext(fixture) { context in
                do {
                    let result = try await ConversationScreenshotRenderer.render(
                        request(
                            messages: [try TimelineTestFixtures.message(id: 1, at: 0)],
                            avatarURL: fixture.url.absoluteString),
                        mediaContext: context)
                    result.removeTemporaryFile()
                    XCTFail("A failed image must not be exported as transient initials")
                } catch {
                    XCTAssertFalse(error is CancellationError)
                }
                XCTAssertEqual(fixture.requestCount, 1)
            }
        }

        func testCancellingCaptureWhileAwaitingMediaThrowsWithoutPNG() async throws {
            let started = expectation(description: "Header avatar download starts")
            let fixture = MediaImageFixture(
                data: Data(), suspended: true, onRequest: { started.fulfill() })
            try await withMediaContext(fixture) { context in
                let request = request(
                    messages: [try TimelineTestFixtures.message(id: 1, at: 0)],
                    avatarURL: fixture.url.absoluteString)
                let task = Task {
                    try await ConversationScreenshotRenderer.render(request, mediaContext: context)
                }
                defer { task.cancel() }
                await fulfillment(of: [started], timeout: 2)
                task.cancel()
                do {
                    let result = try await task.value
                    result.removeTemporaryFile()
                    XCTFail("A cancelled capture must not return a PNG")
                } catch {
                    XCTAssertTrue(error is CancellationError)
                }
            }
        }

        func testMissingRequiredMediaDoesNotUseTheNilAvatarFallback() async throws {
            let invalidImage = try TimelineTestFixtures.message(
                id: 1, at: 0,
                fields: [
                    "hasAttachments": true,
                    "attachments": [
                        [
                            "id": "broken", "url": "", "kind": "image/png", "size": 1,
                            "fileName": "broken.png", "width": 16, "height": 16,
                        ]
                    ],
                ])
            let missingSticker = try TimelineTestFixtures.message(id: 2, at: 1, type: .sticker)
            for message in [invalidImage, missingSticker] {
                do {
                    let result = try await ConversationScreenshotRenderer.render(
                        request(messages: [message]), mediaContext: nil)
                    result.removeTemporaryFile()
                    XCTFail(
                        "Missing required media must fail rather than export placeholder pixels")
                } catch {
                    guard case .renderingFailed? = error as? ConversationScreenshotError else {
                        return XCTFail("Expected an explicit rendering failure, received \(error)")
                    }
                }
            }
        }

        private func withMediaContext(
            _ fixture: MediaImageFixture, operation: (AppMediaContext) async throws -> Void
        ) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString)
            MediaImageURLProtocol.install(fixture)
            defer {
                MediaImageURLProtocol.remove(fixture)
                try? FileManager.default.removeItem(at: directory)
            }
            let downloader = ImageDownloader(name: UUID().uuidString)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MediaImageURLProtocol.self]
            downloader.sessionConfiguration = configuration
            let cache = try ImageCache(name: UUID().uuidString, cacheDirectoryURL: directory)
            let connectivity = ConnectivityMonitor(monitorNetwork: false)
            connectivity.update(.init(status: .satisfied))
            try await operation(
                AppMediaContext(cache: cache, downloader: downloader, connectivity: connectivity))
        }

        private func request(
            messages: [MessageResponse], avatarURL: String? = nil, title: String = "Transcript",
            isDark: Bool = false,
            language: String = "en", locale: Locale = Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!
        ) -> ConversationScreenshotRequest {
            ConversationScreenshotRequest(
                messages: messages,
                chat: ChatListItem(
                    id: "chat", name: "Transcript", avatar: avatarURL, unreadCount: 0,
                    archived: false, kind: .group),
                threadID: nil, threadRoot: nil, title: title, currentUserID: 1,
                isDark: isDark, showAllAvatars: false, showsMessageDetails: true,
                language: language, locale: locale, timeZone: timeZone)
        }
    }
#endif
