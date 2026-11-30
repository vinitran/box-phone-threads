import XCTest
@testable import PhoneFarm

final class ThreadsLoopTests: XCTestCase {
    private enum Stop: ThreadsLoopStop { case done }

    func testRandomPlansAlwaysHaveFivePromotionsFollowedByOneOrTwoReplies() {
        var schedules = Set<[Int]>()
        for _ in 0..<1000 {
            let plan = ThreadsLoop.makePlan()
            XCTAssertEqual(plan.filter { $0.kind == .promotion }.count, 5)
            XCTAssertTrue((10...15).contains(plan.count))
            XCTAssertTrue(plan.allSatisfy { (0..<10800).contains($0.offset) })
            for group in 1...5 {
                let entries = plan.filter { $0.promotionNumber == group }
                XCTAssertEqual(entries.first?.kind, .promotion)
                XCTAssertTrue((1...2).contains(entries.dropFirst().count))
                XCTAssertTrue(entries.dropFirst().allSatisfy { $0.kind == .ordinary })
            }
            for (first, second) in zip(plan, plan.dropFirst()) {
                XCTAssertGreaterThanOrEqual(second.offset - first.offset, 480)
            }
            schedules.insert(plan.map(\.offset))
        }
        XCTAssertGreaterThan(schedules.count, 1)
    }

    @MainActor
    func testTwoCompleteCyclesUseThreeHourWindowsAndFourHourRests() async throws {
        let epoch = Date(timeIntervalSince1970: 0)
        var clock = epoch
        var plans = 0
        var sent: [(Int, ThreadsCommentKind, Date)] = []
        var rests: [(ThreadsLoop.Counts, Date, Date)] = []
        var largestSleep = 0
        do {
            try await ThreadsLoop.run(round: { _, cycle, _, kind, deadline in
                if cycle == 3 { throw Stop.done }
                XCTAssertLessThan(clock, deadline)
                sent.append((cycle, kind, clock))
                clock.addTimeInterval(30)
                return .init(submitted: true, readyForNext: true, message: "test")
            }, closeThreads: {}, event: { event in
                if case let .cycleResting(_, counts, until) = event { rests.append((counts, clock, until)) }
            }, plan: {
                plans += 1
                return ThreadsLoop.makePlan { plans == 1 ? $0.lowerBound : $0.upperBound }
            }, cooldown: { 180 }, now: { clock }, sleep: { seconds in
                largestSleep = max(largestSleep, seconds)
                clock.addTimeInterval(TimeInterval(seconds))
            })
            XCTFail("Expected test stop")
        } catch Stop.done { }
        XCTAssertEqual(sent.filter { $0.0 == 1 && $0.1 == .promotion }.count, 5)
        XCTAssertEqual(sent.filter { $0.0 == 1 && $0.1 == .ordinary }.count, 5)
        XCTAssertEqual(sent.filter { $0.0 == 2 && $0.1 == .promotion }.count, 5)
        XCTAssertEqual(sent.filter { $0.0 == 2 && $0.1 == .ordinary }.count, 10)
        XCTAssertEqual(rests.count, 2)
        XCTAssertEqual(rests[0].1.timeIntervalSince(epoch), 10800)
        XCTAssertEqual(rests[1].1.timeIntervalSince(epoch), 36000)
        for rest in rests {
            XCTAssertEqual(rest.0.promotions, 5)
            XCTAssertEqual(rest.2.timeIntervalSince(rest.1), 14400)
        }
        XCTAssertLessThanOrEqual(largestSleep, 60)
    }

    @MainActor
    func testLateRoundNeverCatchesUpAfterTheWindow() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var calls = 0
        var restCounts: ThreadsLoop.Counts?
        do {
            try await ThreadsLoop.run(round: { _, cycle, _, _, deadline in
                calls += 1
                if cycle == 2 { throw Stop.done }
                clock = deadline.addingTimeInterval(2)
                throw ThreadsLoop.WindowEnded()
            }, closeThreads: {}, event: { event in
                if case let .cycleResting(_, counts, _) = event { restCounts = counts }
            }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
        } catch Stop.done { }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(restCounts?.total, 0)
    }

    @MainActor
    func testWakingAfterTheWindowDoesNotSendOldScheduledComments() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var firstSleep = true
        var calledCycles: [Int] = []
        do {
            try await ThreadsLoop.run(round: { _, cycle, _, _, _ in
                calledCycles.append(cycle)
                throw Stop.done
            }, closeThreads: {}, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.upperBound } }, now: { clock }, sleep: { seconds in
                clock.addTimeInterval(firstSleep ? 10801 : TimeInterval(seconds))
                firstSleep = false
            })
        } catch Stop.done { }
        XCTAssertEqual(calledCycles, [2])
    }

    @MainActor
    func testDelayedSlotsStillHaveACooldown() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var starts: [Date] = []
        var finishes: [Date] = []
        do {
            try await ThreadsLoop.run(round: { _, _, _, _, _ in
                if starts.count == 2 { throw Stop.done }
                starts.append(clock)
                clock.addTimeInterval(1600)
                finishes.append(clock)
                return .init(submitted: true, readyForNext: true, message: "test")
            }, closeThreads: {}, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, cooldown: { 180 },
               now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
        } catch Stop.done { }
        XCTAssertGreaterThanOrEqual(starts[1].timeIntervalSince(finishes[0]), 180)
    }

    @MainActor
    func testFailedRoundRestartsAndRetriesThenSucceeds() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var calls = 0
        var recoveries: [String] = []
        var retryWaits: [Int] = []
        var submittedCounts: [Int] = []
        do {
            try await ThreadsLoop.run(round: { _, _, _, _, _ in
                calls += 1
                if submittedCounts.count == 1 { throw Stop.done }
                if calls == 1 { throw TypingError.commandFailed("test") }
                if calls == 2 { return .init(submitted: false, readyForNext: false, message: "feed chưa tải") }
                return .init(submitted: true, readyForNext: true, message: "ok")
            }, closeThreads: {}, recover: { recoveries.append($0) }, event: { event in
                if case let .retrying(_, _, _, _, _, until) = event { retryWaits.append(Int(until.timeIntervalSince(clock))) }
                if case let .submitted(_, counts) = event { submittedCounts.append(counts.total) }
            }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
            XCTFail("Expected test stop")
        } catch Stop.done { }
        XCTAssertEqual(recoveries.count, 2)
        XCTAssertTrue(recoveries[0].contains("ADB"))
        XCTAssertEqual(recoveries[1], "feed chưa tải")
        XCTAssertEqual(retryWaits, [60, 180])
        XCTAssertEqual(submittedCounts, [1])
    }

    @MainActor
    func testSlotsThatKeepFailingAreSkippedThenTheWindowRests() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var calls: [Int] = []
        var skipped = 0
        var abandoned = 0
        var rested = false
        do {
            try await ThreadsLoop.run(round: { _, cycle, _, _, _ in
                if cycle == 2 { throw Stop.done }
                calls.append(cycle)
                return .init(submitted: false, readyForNext: false, message: "draft exists")
            }, closeThreads: {}, event: { event in
                if case .skipped = event { skipped += 1 }
                if case .windowAbandoned = event { abandoned += 1 }
                if case .cycleResting = event { rested = true }
                if case .submitted = event { XCTFail("Nothing was sent") }
            }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
            XCTFail("Expected test stop")
        } catch Stop.done { }
        // Three slots, each tried once and retried three times, then the window rests until cycle 2.
        XCTAssertEqual(calls.count, 12)
        XCTAssertEqual(skipped, 2)
        XCTAssertEqual(abandoned, 1)
        XCTAssertTrue(rested)
    }

    @MainActor
    func testUnconfirmedPostIsNotRetried() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var calls = 0
        var retried = false
        do {
            try await ThreadsLoop.run(round: { _, _, _, _, _ in
                calls += 1
                if calls == 2 { throw Stop.done }
                return .init(submitted: false, readyForNext: false, message: "post unconfirmed", retryable: false)
            }, closeThreads: {}, event: { event in
                if case .retrying = event { retried = true }
            }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
        } catch Stop.done { }
        XCTAssertFalse(retried)
        XCTAssertEqual(calls, 2) // the next slot ran
    }

    @MainActor
    func testWaitsInsideTheWindowAreSpentBrowsingAndNeverRunIntoTheNextComment() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var rounds: [Date] = []
        var passes: [(start: Date, seconds: Int)] = []
        var closes: [Date] = []
        do {
            try await ThreadsLoop.run(round: { _, cycle, _, _, _ in
                if cycle == 2 { throw Stop.done }
                rounds.append(clock)
                clock.addTimeInterval(30)
                return .init(submitted: true, readyForNext: true, message: "ok")
            }, closeThreads: { closes.append(clock) }, browse: { seconds in
                passes.append((clock, seconds))
                clock.addTimeInterval(TimeInterval(seconds))
            }, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, cooldown: { 180 },
               now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
            XCTFail("Expected test stop")
        } catch Stop.done { }
        let window = TimeInterval(ThreadsLoop.activeSeconds)
        XCTAssertEqual(rounds.count, 10)
        // Threads is no longer closed after each comment, only when the window ends.
        XCTAssertEqual(closes, [Date(timeIntervalSince1970: window)])
        for pass in passes {
            let end = pass.start.addingTimeInterval(TimeInterval(pass.seconds))
            XCTAssertLessThanOrEqual(pass.seconds, ThreadsLoop.browsePassSeconds.upperBound)
            XCTAssertGreaterThanOrEqual(pass.seconds, ThreadsLoop.browseMinimumSeconds - ThreadsLoop.browseMarginSeconds)
            // No browsing during the four-hour rest, and never into the next comment.
            XCTAssertLessThanOrEqual(end.timeIntervalSince1970, window - TimeInterval(ThreadsLoop.browseMarginSeconds))
            if let next = rounds.first(where: { $0 > pass.start }) {
                XCTAssertLessThanOrEqual(end, next.addingTimeInterval(-TimeInterval(ThreadsLoop.browseMarginSeconds)))
            }
        }
        // Each wait leaves less than a minute unbrowsed.
        let browsed = passes.reduce(0) { $0 + $1.seconds }
        let busy = rounds.count * 30
        XCTAssertGreaterThanOrEqual(browsed, Int(window) - busy - (rounds.count + 1) * ThreadsLoop.browseMinimumSeconds)
    }

    @MainActor
    func testFailedBrowsingWaitsAMinuteAndKeepsTheSchedule() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var rounds: [Date] = []
        var attempts: [Date] = []
        var failures: [String] = []
        do {
            try await ThreadsLoop.run(round: { _, _, _, _, _ in
                rounds.append(clock)
                if rounds.count == 2 { throw Stop.done }
                clock.addTimeInterval(30)
                return .init(submitted: true, readyForNext: true, message: "ok")
            }, closeThreads: {}, browse: { _ in
                attempts.append(clock)
                // First a pass that returns at once, then one that fails.
                if attempts.count > 1 { throw ThreadsAutomation.BrowseError(errorDescription: "không thấy feed") }
            }, event: { event in
                if case let .browseFailed(reason, retryAt) = event {
                    failures.append(reason)
                    XCTAssertEqual(retryAt.timeIntervalSince(clock), TimeInterval(ThreadsLoop.browseRetrySeconds))
                }
            }, plan: { [.init(kind: .promotion, offset: 0, promotionNumber: 1), .init(kind: .ordinary, offset: 0, promotionNumber: 1)] },
               cooldown: { 180 }, now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
        } catch Stop.done { }
        XCTAssertEqual(rounds.count, 2)
        XCTAssertEqual(rounds[1].timeIntervalSince(rounds[0]), 30 + 180)
        XCTAssertEqual(attempts.map { Int($0.timeIntervalSince(rounds[0])) }, [30, 90, 150])
        XCTAssertEqual(failures, [ThreadsLoop.BrowseReturnedEarly().localizedDescription, "không thấy feed", "không thấy feed"])
    }

    @MainActor
    func testStopErrorWhileBrowsingEndsTheLoop() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var rounds = 0
        do {
            try await ThreadsLoop.run(round: { _, _, _, _, _ in
                rounds += 1
                clock.addTimeInterval(30)
                return .init(submitted: true, readyForNext: true, message: "ok")
            }, closeThreads: {}, browse: { _ in throw Stop.done }, event: { _ in },
               plan: { ThreadsLoop.makePlan { $0.lowerBound } }, cooldown: { 180 },
               now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
            XCTFail("Expected the stop error")
        } catch Stop.done { }
        XCTAssertEqual(rounds, 1)
    }

    @MainActor
    func testBrowsingEndsBeforeAProfileSliceEnds() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        var passes: [Int] = []
        do {
            try await ThreadsRunContext.$deadline.withValue(Date(timeIntervalSince1970: 200)) {
                try await ThreadsLoop.run(round: { _, _, _, _, _ in
                    clock.addTimeInterval(30)
                    return .init(submitted: true, readyForNext: true, message: "ok")
                }, closeThreads: {}, browse: { seconds in
                    passes.append(seconds)
                    clock.addTimeInterval(TimeInterval(seconds))
                }, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, cooldown: { 180 },
                   browsePass: { 300 }, now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
            }
            XCTFail("Expected the slice to end")
        } catch is ThreadsLoop.SliceEnded { }
        // The minute after Post (30–90 s) is browsed, then the rest of the wait up to the slice end.
        XCTAssertEqual(passes, [60 - ThreadsLoop.browseMarginSeconds, 200 - 90 - ThreadsLoop.browseMarginSeconds])
    }

    @MainActor
    func testAConfirmedPostGoesStraightOnButAnUnconfirmedOneKeepsThreadsOpenAMinute() async throws {
        for confirmed in [true, false] {
            var clock = Date(timeIntervalSince1970: 0)
            var keptOpen: [TimeInterval] = []
            var firstPass: Date?
            do {
                try await ThreadsLoop.run(round: { _, _, _, _, _ in
                    if firstPass != nil { throw Stop.done }
                    clock.addTimeInterval(30)
                    return .init(submitted: true, readyForNext: true, message: "ok", postConfirmed: confirmed)
                }, closeThreads: { XCTFail("Threads is not closed between comments while browsing") }, browse: { seconds in
                    if firstPass == nil { firstPass = clock }
                    clock.addTimeInterval(TimeInterval(seconds))
                }, event: { event in
                    if case let .keepingOpen(_, _, until) = event { keptOpen.append(until.timeIntervalSince(clock)) }
                }, plan: { [.init(kind: .promotion, offset: 0, promotionNumber: 1), .init(kind: .ordinary, offset: 0, promotionNumber: 1)] },
                   cooldown: { 180 }, now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
                XCTFail("Expected test stop")
            } catch Stop.done { }
            XCTAssertEqual(keptOpen, confirmed ? [] : [60], "Posted confirmed: \(confirmed)")
            XCTAssertEqual(firstPass, Date(timeIntervalSince1970: 30), "Browsing starts right after the round either way")
        }
    }

    @MainActor
    func testALateWindowDropsOrdinaryRepliesBeforeItsPromotions() async throws {
        for roundSeconds in [30, 1500] {
            var clock = Date(timeIntervalSince1970: 0)
            var sent: [ThreadsCommentKind] = []
            var dropped = 0
            do {
                try await ThreadsLoop.run(round: { _, cycle, _, kind, _ in
                    if cycle == 2 { throw Stop.done }
                    sent.append(kind)
                    clock.addTimeInterval(TimeInterval(roundSeconds))
                    return .init(submitted: true, readyForNext: true, message: "ok")
                }, closeThreads: {}, event: { event in
                    if case .ordinaryDropped = event { dropped += 1 }
                }, plan: { ThreadsLoop.makePlan { $0.lowerBound } }, cooldown: { 180 },
                   now: { clock }, sleep: { clock.addTimeInterval(TimeInterval($0)) })
                XCTFail("Expected test stop")
            } catch Stop.done { }
            XCTAssertEqual(sent.filter { $0 == .promotion }.count, 5, "Every promotion is sent (rounds of \(roundSeconds) s)")
            if roundSeconds == 30 {
                XCTAssertEqual(dropped, 0, "On schedule nothing is dropped")
                XCTAssertEqual(sent.filter { $0 == .ordinary }.count, 5)
            } else {
                XCTAssertGreaterThan(dropped, 0, "Running 25 minutes per comment, ordinary replies make room")
            }
        }
    }

    @MainActor
    func testCancellationInterruptsScheduledWait() async throws {
        let task = Task {
            try await ThreadsLoop.run(round: { _, _, _, _, _ in
                XCTFail("Cancelled waiting task must not post")
                return .init(submitted: true, readyForNext: true, message: "")
            }, closeThreads: {}, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.upperBound } })
        }
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
    }

    func testPostingDeadlineBoundaryAndOrdinaryReplyPolicy() throws {
        let deadline = Date()
        XCTAssertThrowsError(try ThreadsLoop.checkDeadline(deadline, now: deadline)) { XCTAssertTrue($0 is ThreadsLoop.WindowEnded) }
        XCTAssertNoThrow(try ThreadsLoop.checkDeadline(deadline, now: deadline.addingTimeInterval(-1)))
        XCTAssertFalse(ThreadsCommentKind.ordinary.allows("Bạn tải Hoàn Xu để lấy mã giới thiệu nhé."))
        XCTAssertFalse(ThreadsCommentKind.ordinary.allows("Bạn có thể tải app trên Google Play."))
        XCTAssertTrue(ThreadsCommentKind.ordinary.allows("Bạn ưu tiên độ bền hay trọng lượng của ba lô."))
        XCTAssertTrue(ThreadsCommentKind.ordinary.allows("Trường hợp trả hàng này có được hoàn tiền không."))
    }

    func testOrdinaryModeDoesNotRequireAnImageFolder() throws {
        let settings = ThreadsSettings(topics: "du lịch", replyPrompt: "prompt", imageFolder: "/nonexistent-phone-farm-image-folder")
        XCTAssertNoThrow(try settings.validated(validateImages: false))
        XCTAssertThrowsError(try settings.validated())
    }

    @MainActor
    func testOrdinaryAIUsesSeparatePromptAndRejectsAnAdvertisingReply() async throws {
        let settings = ThreadsSettings(topics: "SHILL_TOPIC_SENTINEL", replyPrompt: "SHILL_PROMPT_SENTINEL", imageFolder: "", environment: .dev)
        let posts = [ThreadsReplyAI.Candidate(index: 1, text: "Mình cần mua một chiếc ba lô nhẹ.", canLike: false, canReply: true),
                     ThreadsReplyAI.Candidate(index: 2, text: "Hôm nay trời đẹp.", canLike: true, canReply: false)]
        var calls = 0
        let decision = try await ThreadsReplyAI.choose(from: posts, key: "unused", settings: settings, kind: .ordinary, completion: { system, _ in
            XCTAssertFalse(system.contains("SHILL_PROMPT_SENTINEL"))
            XCTAssertFalse(system.contains("SHILL_TOPIC_SENTINEL"))
            calls += 1
            let text = calls == 1 ? "Bạn tải Hoàn Xu để lấy mã giới thiệu." : "Bạn thường mang laptop hay chỉ cần đựng đồ gọn nhẹ."
            let data = try JSONSerialization.data(withJSONObject: ["like": 2, "reply": ["index": 1, "text": text]])
            return String(decoding: data, as: UTF8.self)
        })
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(decision.reply.text.contains("laptop"))
        XCTAssertEqual(decision.like, 2)
    }

    @MainActor
    func testPromotionStillUsesTheConfiguredPrompt() async throws {
        let settings = ThreadsSettings(topics: "TOPIC_SENTINEL", replyPrompt: "PROMO_PROMPT_SENTINEL", imageFolder: "", environment: .dev)
        let posts = [ThreadsReplyAI.Candidate(index: 1, text: "Bài hỏi mua đồ.", canLike: false, canReply: true)]
        let result = try await ThreadsReplyAI.choose(from: posts, key: "unused", settings: settings, kind: .promotion, completion: { system, _ in
            XCTAssertTrue(system.contains("PROMO_PROMPT_SENTINEL"))
            XCTAssertTrue(system.contains("TOPIC_SENTINEL"))
            return #"{"like":null,"reply":{"index":1,"text":"Bạn đang tìm sản phẩm trong tầm giá nào."}}"#
        })
        XCTAssertNil(result.like)
    }

    func testMissingImageFolderSaysWhichFolder() throws {
        let settings = ThreadsSettings(topics: "x", replyPrompt: "x", imageFolder: "/no/such/phone-farm-images", replyPrompts: nil)
        XCTAssertThrowsError(try settings.images()) {
            XCTAssertTrue($0.localizedDescription.contains("/no/such/phone-farm-images"), $0.localizedDescription)
        }
    }
}
