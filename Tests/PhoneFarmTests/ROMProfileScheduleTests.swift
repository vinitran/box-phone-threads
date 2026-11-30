import XCTest
@testable import PhoneFarm

/// Several profiles on one phone: fair turns, a failing profile locked alone, and a schedule that
/// survives a restart. A fake clock and callbacks only; no phone or account is touched.
@MainActor
final class ROMProfileScheduleTests: XCTestCase {
    private enum Stop: ThreadsLoopStop { case done }
    private struct ProxyDown: LocalizedError { var errorDescription: String? { "proxy không qua kiểm tra" } }

    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: TimeInterval) { date.addTimeInterval(seconds) }
    }

    private final class MemoryStore {
        var records: [String: ROMProfileSchedule.Record] = [:]
        var store: ROMProfileSchedule.Store {
            ROMProfileSchedule.Store(load: { [unowned self] in self.records[$0] }, save: { [unowned self] in self.records[$0] = $1 })
        }
    }

    private func profile(_ user: Int) -> ROMProfile {
        .init(id: "profile-\(user)", userId: user, name: "P\(user)",
              proxy: .init(type: "http", host: "proxy\(user).example", port: 8080,
                           routing: "enforced", transport: "device", authenticated: true))
    }

    /// A whole window in one step: three hours pass, then the profile rests four hours.
    private func quickWindow(_ clock: Clock, log: @escaping (String, Date) -> Void) -> (ROMProfile, ThreadsLoop.State) async throws -> Void {
        { profile, state in
            log(profile.id, clock.date)
            if let rest = state.restUntil { XCTAssertGreaterThanOrEqual(clock.date, rest, "\(profile.name) ran before its rest ended") }
            clock.advance(TimeInterval(ThreadsLoop.activeSeconds))
            state.restUntil = clock.date.addingTimeInterval(TimeInterval(ThreadsLoop.cycleRestSeconds))
            throw ThreadsLoop.CycleRest(until: state.restUntil!)
        }
    }

    func testThreeProfilesTakeFairTurnsWithoutIdleTimeOrShortRest() async throws {
        let a = profile(10), b = profile(11), c = profile(12), clock = Clock()
        var windows: [(String, Date)] = [], current = a.id, waits = 0
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: a.id, prepare: { target in
                if windows.count == 9 { throw Stop.done }
                if current != target.id { clock.advance(180); current = target.id }
            }, runWindow: quickWindow(clock) { windows.append(($0, $1)) },
               stopSession: { _ in true }, event: { _ in },
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 },
               sleepUntil: { waits += 1; clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(windows.map(\.0), [a, b, c, a, b, c, a, b, c].map(\.id))
        // With three profiles each one has rested at least four hours by its next turn, so the phone never idles.
        XCTAssertEqual(waits, 0)
        for (index, window) in windows.enumerated().dropFirst() {
            XCTAssertLessThanOrEqual(window.1.timeIntervalSince(windows[index - 1].1), TimeInterval(ThreadsLoop.activeSeconds) + 180)
        }
    }

    func testFailingProfileIsLockedAloneWhileOthersKeepRunning() async throws {
        let a = profile(10), b = profile(11), c = profile(12), clock = Clock(), memory = MemoryStore()
        var windows: [String] = [], closed: [String] = [], notices: [String] = [], bFails = 1
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: a.id, prepare: { target in
                if windows.count == 5 { throw Stop.done }
                if target.id == b.id && bFails > 0 { bFails -= 1; throw ProxyDown() }
            }, runWindow: quickWindow(clock) { id, _ in windows.append(id) },
               stopSession: { closed.append($0.id); return true }, event: { _ in },
               store: memory.store, classify: { $0 is ProxyDown ? .profile : .device },
               notice: { _, message in notices.append(message) },
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        // B failed once: Threads was closed for B, C took the phone, and B ran after its one-hour lock.
        XCTAssertEqual(windows, [a.id, c.id, b.id, a.id, c.id])
        XCTAssertTrue(closed.contains(b.id))
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("P11 tạm khóa"))
        XCTAssertEqual(memory.records[b.id]?.health, ROMProfileSchedule.Health(), "A successful preparation clears the lock")
    }

    func testTwoDifferentProfilesFailingBackToBackStopsEverything() async throws {
        let a = profile(10), b = profile(11), c = profile(12), clock = Clock()
        var prepared: [String] = []
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: a.id, prepare: { target in
                prepared.append(target.id)
                throw ProxyDown()
            }, runWindow: { _, _ in XCTFail("No window may start") },
               stopSession: { _ in true }, event: { _ in }, classify: { _ in .profile },
               now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch is ROMProfileAlternation.RepeatedFailures {}
        XCTAssertEqual(prepared, [a.id, b.id], "C is never tried once two different profiles failed in a row")
    }

    func testDeviceFailureStillStopsEverything() async throws {
        let a = profile(10), b = profile(11), c = profile(12)
        var prepared = 0
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: a.id, prepare: { _ in
                prepared += 1
                throw ROMError.resultUnknown
            }, runWindow: { _, _ in XCTFail() }, stopSession: { _ in true }, event: { _ in },
               classify: DeviceManager.failureScope)
            XCTFail("Must stop")
        } catch let error as ROMError { XCTAssertEqual(error, .resultUnknown) }
        XCTAssertEqual(prepared, 1)
    }

    func testThreeFailuresInARowTurnTheProfileOffAndTheRestContinue() async throws {
        let a = profile(10), b = profile(11), clock = Clock(), memory = MemoryStore()
        var windows: [String] = [], bAttempts: [Date] = []
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { target in
                if windows.count == 3 { throw Stop.done }
                if target.id == b.id { bAttempts.append(clock.date); throw ProxyDown() }
            }, runWindow: quickWindow(clock) { id, _ in windows.append(id) },
               stopSession: { _ in true }, event: { _ in },
               store: memory.store, classify: { $0 is ProxyDown ? .profile : .device },
               now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(windows, [a.id, a.id, a.id])
        XCTAssertEqual(bAttempts.count, 3)
        // Retried an hour later, minus the few minutes the runner prepares ahead of time.
        let gap = bAttempts[1].timeIntervalSince(bAttempts[0])
        XCTAssertGreaterThanOrEqual(gap, ROMProfileSchedule.retrySeconds - 300)
        XCTAssertLessThanOrEqual(gap, ROMProfileSchedule.retrySeconds)
        XCTAssertEqual(memory.records[b.id]?.health.disabled, true)
        XCTAssertEqual(memory.records[b.id]?.health.failures, 3)
    }

    func testEveryProfileTurnedOffStopsWithTheReasons() async throws {
        let a = profile(10), b = profile(11), memory = MemoryStore()
        for id in [a.id, b.id] {
            memory.records[id] = .init(health: .init(failures: 3, retryAt: nil, disabled: true, reason: "thiếu Threads"))
        }
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { _ in XCTFail() },
                runWindow: { _, _ in XCTFail() }, stopSession: { _ in true }, event: { _ in }, store: memory.store)
            XCTFail("Must stop")
        } catch let error as ROMProfileAlternation.AllDisabled {
            XCTAssertTrue(error.localizedDescription.contains("P10: thiếu Threads"))
        }
    }

    /// The app stops in the middle of A's window. After a restart A continues the same plan without
    /// resending claimed slots, and nobody runs before its saved rest ends.
    func testRestartResumesTheSavedWindowWithoutResendingOrShorteningRest() async throws {
        let a = profile(10), b = profile(11), clock = Clock(), memory = MemoryStore()
        var sent: [(String, Int)] = [], plans = 0, rounds = 0
        func window(stopAfter: Int?) -> (ROMProfile, ThreadsLoop.State) async throws -> Void {
            { profile, state in
                try await ThreadsLoop.run(state: state, yieldAtCycleRest: true, round: { _, _, ordinal, _, _ in
                    rounds += 1
                    if let stopAfter, rounds > stopAfter { throw Stop.done }
                    sent.append((profile.id, ordinal))
                    clock.advance(300)
                    return .init(submitted: true, readyForNext: true, message: "fixture")
                }, closeThreads: {}, event: { _ in }, plan: {
                    plans += 1
                    return ThreadsLoop.makePlan { $0.lowerBound }
                }, cooldown: { 180 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }
        }
        // First run: A sends three comments, then the app goes away.
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { _ in },
                runWindow: window(stopAfter: 3), stopSession: { _ in true }, event: { _ in }, store: memory.store,
                now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(sent.map(\.1), [1, 2, 3])
        XCTAssertEqual(memory.records[a.id]?.state.nextSlot, 4, "The interrupted fourth slot stays claimed")
        XCTAssertEqual(memory.records[a.id]?.commentsToday, 3)

        // Second run with the saved schedule: same plan, slot 4 is not retried, A finishes its window and rests.
        clock.advance(600)
        rounds = 0
        var prepared: [String] = []
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { target in
                if prepared.count == 2 { throw Stop.done }
                prepared.append(target.id)
            }, runWindow: window(stopAfter: nil), stopSession: { _ in true }, event: { _ in }, store: memory.store,
               now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(plans, 2, "A kept its plan; B planned its own window")
        XCTAssertEqual(prepared, [a.id, b.id])
        let aSent = sent.filter { $0.0 == a.id }.map(\.1)
        XCTAssertEqual(aSent.count, Set(aSent).count, "No ordinal is sent twice")
        XCTAssertEqual(memory.records[a.id]?.state.counts.total, aSent.count)
        XCTAssertEqual(aSent.count, (memory.records[a.id]?.state.slots.count ?? 0) - 1, "Only the interrupted slot is skipped")
        XCTAssertNotNil(memory.records[a.id]?.state.restUntil)

        // Third run: both are resting from the saved schedule; whichever goes next does not start before its rest ends.
        let rests = [a.id: memory.records[a.id]!.state.restUntil!, b.id: memory.records[b.id]!.state.restUntil!]
        var started: String?
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: b.id, prepare: { _ in },
                runWindow: { profile, _ in
                    XCTAssertGreaterThanOrEqual(clock.date, rests[profile.id]!)
                    started = profile.id
                    throw Stop.done
                }, stopSession: { _ in true }, event: { _ in }, store: memory.store,
                now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(started, a.id, "A rested first, so it goes first")
    }

    func testSnapshotRoundTripsThroughSQLite() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phone-farm-schedule-\(UUID().uuidString).sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        let storage = try PhoneFarmStore(databaseURL: url)
        let store = ROMProfileSchedule.Store.sqlite(storage, serial: "serial-1")
        let state = ThreadsLoop.State()
        state.beginIfNeeded(at: Date(timeIntervalSince1970: 1_800_000_000)) { ThreadsLoop.makePlan { $0.lowerBound } }
        state.nextSlot = 3
        state.counts = .init(promotions: 1, ordinary: 2)
        state.restUntil = Date(timeIntervalSince1970: 1_800_030_000)
        var record = ROMProfileSchedule.Record(state: state.snapshot)
        record.health = .init(failures: 2, retryAt: Date(timeIntervalSince1970: 1_800_003_600), disabled: false, reason: "proxy")
        store.save("profile-a", record)
        XCTAssertEqual(store.load("profile-a"), record)
        XCTAssertNil(store.load("profile-b"))
        XCTAssertNil(ROMProfileSchedule.Store.sqlite(storage, serial: "serial-2").load("profile-a"), "Records are per phone")
        let restored = ThreadsLoop.State(record.state)
        XCTAssertEqual(restored.snapshot, state.snapshot)
    }

    func testTodayCountAddsOnlyNewCommentsAndResetsOnANewDay() {
        let day1 = Date(timeIntervalSince1970: 1_800_000_000)
        var snapshot = ThreadsLoop.State.Snapshot(cycle: 1, start: day1)
        var record = ROMProfileSchedule.Record(state: snapshot)
        snapshot.counts = .init(promotions: 1, ordinary: 1)
        record = ROMProfileSchedule.counting(record, newState: snapshot, at: day1)
        snapshot.counts = .init(promotions: 2, ordinary: 1)
        record = ROMProfileSchedule.counting(record, newState: snapshot, at: day1)
        XCTAssertEqual(record.commentsToday, 3)
        snapshot.nextSlot += 1 // A change without a new comment.
        record = ROMProfileSchedule.counting(record, newState: snapshot, at: day1)
        XCTAssertEqual(record.commentsToday, 3)
        snapshot = .init(cycle: 2, start: nil) // New cycle: counts start over without subtracting.
        record = ROMProfileSchedule.counting(record, newState: snapshot, at: day1)
        XCTAssertEqual(record.commentsToday, 3)
        snapshot.counts = .init(promotions: 1, ordinary: 0)
        record = ROMProfileSchedule.counting(record, newState: snapshot, at: day1.addingTimeInterval(86_400))
        XCTAssertEqual(record.commentsToday, 1, "A new day starts from zero")
    }

    func testStaleSavedWindowDoesNotAddAnotherFourHoursOfRest() async throws {
        let clock = Clock()
        let state = ThreadsLoop.State(.init(cycle: 1, start: clock.date.addingTimeInterval(-86_400),
                                            slots: ThreadsLoop.makePlan { $0.lowerBound }, nextSlot: 2))
        do {
            try await ThreadsLoop.run(state: state, yieldAtCycleRest: true, round: { _, cycle, _, _, _ in
                XCTAssertEqual(cycle, 2, "A window whose deadline passed a day ago sends nothing")
                throw Stop.done
            }, closeThreads: {}, event: { _ in }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            XCTFail("Must stop")
        } catch Stop.done {}
        // The rest from yesterday's deadline has passed, so the next cycle begins right away with a new plan.
        XCTAssertEqual(state.cycle, 2)
        XCTAssertNotNil(state.start)
    }

    func testTodayCountMatchesCommentsSentAcrossARealCycleChange() async throws {
        // Start shortly after local midnight so both windows and the rest fall on one day.
        let clock = Clock()
        clock.date = Calendar.current.startOfDay(for: clock.date).addingTimeInterval(1800)
        let state = ThreadsLoop.State()
        var record = ROMProfileSchedule.Record(), sent = 0
        let firstWindow = ThreadsLoop.makePlan { $0.lowerBound }.count
        state.onChange = { record = ROMProfileSchedule.counting(record, newState: state.snapshot, at: clock.date) }
        do {
            try await ThreadsLoop.run(state: state, round: { _, _, _, _, _ in
                if sent == firstWindow + 2 { throw Stop.done }
                sent += 1
                clock.advance(300)
                return .init(submitted: true, readyForNext: true, message: "fixture")
            }, closeThreads: {}, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.lowerBound } },
               cooldown: { 180 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(state.cycle, 2)
        XCTAssertEqual(record.commentsToday, sent, "The first window's comments are not added again when the cycle changes")
    }

    func testWindowCutByARestartResumesFirst() async throws {
        let a = profile(10), b = profile(11), clock = Clock(), memory = MemoryStore()
        // B was an hour into its window when the app stopped; A is the active Android user.
        memory.records[b.id] = .init(state: .init(cycle: 1, start: clock.date.addingTimeInterval(-3600),
                                                  slots: ThreadsLoop.makePlan { $0.lowerBound }, nextSlot: 2))
        var first: String?
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { _ in },
                runWindow: { profile, _ in first = profile.id; throw Stop.done }, stopSession: { _ in true }, event: { _ in },
                store: memory.store, now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(first, b.id)
    }

    func testWindowResumedAfterItsDeadlineRestsFromTheDeadline() async throws {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-TimeInterval(ThreadsLoop.activeSeconds) - 1800)
        let state = ThreadsLoop.State(.init(cycle: 1, start: start, slots: ThreadsLoop.makePlan { $0.lowerBound }, nextSlot: 2))
        do {
            try await ThreadsLoop.run(state: state, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                XCTFail("Nothing is sent after the deadline"); throw Stop.done
            }, closeThreads: {}, event: { _ in }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            XCTFail("Must yield")
        } catch let rest as ThreadsLoop.CycleRest {
            XCTAssertEqual(rest.until, start.addingTimeInterval(TimeInterval(ThreadsLoop.activeSeconds + ThreadsLoop.cycleRestSeconds)))
        }
    }

    func testProfileTurnedBackOnDoesNotShowAsOffAgain() async throws {
        let a = profile(10), b = profile(11), c = profile(12), clock = Clock(), memory = MemoryStore()
        memory.records[a.id] = .init(health: .init(failures: 3, retryAt: nil, disabled: true, reason: "proxy"))
        var entries: [ROMProfileSchedule.Entry] = []
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: b.id, prepare: { _ in },
                runWindow: { _, state in
                    memory.records[a.id]!.health = .init() // The "Bật lại" button, while B is running.
                    state.nextSlot += 1 // Any change refreshes the table.
                    throw Stop.done
                }, stopSession: { _ in true }, event: { _ in }, store: memory.store,
                schedule: { entries = $0 }, now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(entries.first { $0.id == a.id }?.phase, .ready)
    }

    func testProxyDyingMidWindowLocksOnlyThatProfileAndItsWindowResumesLater() async throws {
        let a = profile(10), b = profile(11), clock = Clock(), memory = MemoryStore()
        var windows: [String] = [], closed: [String] = [], aDies = true
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { _ in
                if windows.count == 3 { throw Stop.done }
            }, runWindow: { profile, state in
                windows.append(profile.id)
                if profile.id == a.id && aDies {
                    aDies = false
                    state.beginIfNeeded(at: clock.date) { ThreadsLoop.makePlan { $0.lowerBound } }
                    state.nextSlot = 2
                    clock.advance(1800)
                    throw ProxyDown()
                }
                if profile.id == a.id {
                    XCTAssertEqual(state.nextSlot, 2, "A resumes its own window; claimed slots stay claimed")
                }
                clock.advance(TimeInterval(ThreadsLoop.activeSeconds))
                state.restUntil = clock.date.addingTimeInterval(TimeInterval(ThreadsLoop.cycleRestSeconds))
                throw ThreadsLoop.CycleRest(until: state.restUntil!)
            }, stopSession: { closed.append($0.id); return true }, event: { _ in },
               store: memory.store, classify: { $0 is ProxyDown ? .profile : .device },
               now: { clock.date }, uptime: { 0 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(windows, [a.id, b.id, a.id])
        XCTAssertEqual(closed.first, a.id, "A's Threads is closed as soon as its proxy fails")
    }

    func testTurnsVisitTheEarliestDueProfileForOneOrTwoCommentsAndKeepEachSchedule() async throws {
        let a = profile(10), b = profile(11), c = profile(12), clock = Clock(), memory = MemoryStore()
        struct Sent { let profile: String; let cycle: Int; let kind: ThreadsCommentKind; let at: Date; let start: Date }
        var sent: [Sent] = [], visits: [(String, Int)] = [], current = a.id, inRound = false
        let turn: TimeInterval = 15 * 60
        do {
            try await ROMProfileAlternation.run(profiles: [a, b, c], startingAt: a.id, prepare: { target in
                XCTAssertFalse(inRound, "Never switch while a comment is being typed or sent")
                if sent.count >= 60 { throw Stop.done }
                if current != target.id { clock.advance(150); current = target.id }
            }, runWindow: { profile, state in
                let before = sent.count
                defer { visits.append((profile.id, sent.count - before)) }
                try await ThreadsLoop.run(state: state, yieldAtCycleRest: true, round: { _, cycle, _, kind, _ in
                    inRound = true
                    defer { inRound = false }
                    clock.advance(240) // Reading the feed, then typing and sending.
                    sent.append(.init(profile: profile.id, cycle: cycle, kind: kind, at: clock.date, start: state.start!))
                    return .init(submitted: true, readyForNext: true, message: "fixture")
                }, closeThreads: {}, event: { _ in }, plan: { ThreadsLoop.makePlan { $0.lowerBound } },
                   cooldown: { 180 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }, stopSession: { _ in true }, event: { _ in }, store: memory.store, turns: .fixed(turn...turn),
               now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        XCTAssertEqual(visits.prefix(6).map(\.0), [a, b, c, a, b, c].map(\.id), "A → B → C → A")
        for (index, visit) in visits.enumerated() {
            XCTAssertTrue((1...ThreadsLoop.commentsPerTurn).contains(visit.1), "Visit \(index) sent \(visit.1); a visit is only made for a due comment")
        }
        for id in [a.id, b.id, c.id] {
            let own = sent.filter { $0.profile == id }
            XCTAssertEqual(own.first?.kind, .promotion)
            for (previous, next) in zip(own, own.dropFirst()) {
                if next.kind == .ordinary { XCTAssertEqual(previous.kind, .promotion, "Every reply follows its promotion, in order") }
                XCTAssertLessThan(next.at, next.start.addingTimeInterval(TimeInterval(ThreadsLoop.activeSeconds) + 300))
                if next.cycle != previous.cycle {
                    let rested = previous.start.addingTimeInterval(TimeInterval(ThreadsLoop.activeSeconds + ThreadsLoop.cycleRestSeconds))
                    XCTAssertGreaterThanOrEqual(next.at, rested, "No comment before the four-hour rest ends")
                }
            }
            XCTAssertGreaterThan(Set(own.map(\.cycle)).count, 1, "The run covers more than one cycle")
        }
    }

    func testTurnEndNeverInterruptsARoundAndYieldsAfterTheGraceMinute() async throws {
        let clock = Clock(), state = ThreadsLoop.State()
        var trace: [String] = []
        do {
            try await ThreadsRunContext.$turnEnd.withValue(clock.date.addingTimeInterval(60)) {
                try await ThreadsLoop.run(state: state, yieldAtCycleRest: true, round: { _, _, _, _, limit in
                    XCTAssertGreaterThan(limit, clock.date.addingTimeInterval(3600), "The turn end is not a limit for the round")
                    clock.advance(300) // Runs past the turn end.
                    trace.append("sent")
                    return .init(submitted: true, readyForNext: true, message: "fixture")
                }, closeThreads: { trace.append("close") }, event: { _ in },
                   plan: { ThreadsLoop.makePlan { $0.lowerBound } }, cooldown: { 180 },
                   now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }
            XCTFail("Must yield")
        } catch is ThreadsLoop.TurnEnded {}
        XCTAssertEqual(trace, ["sent", "close"], "The comment finished, Threads stayed open a minute, then closed")
        XCTAssertEqual(state.counts.total, 1)
        XCTAssertEqual(state.nextSlot, 1, "The next slot is kept for the next visit")
    }

    func testTurnWaitsAreSpentBrowsingWithTheProfileOnThePhoneAndClosedBeforeASwitch() async throws {
        let a = profile(10), b = profile(11), clock = Clock(), memory = MemoryStore()
        var trace: [(String, String, Date)] = [], current = a.id, windowStart: [String: Date] = [:], sent = 0
        do {
            try await ROMProfileAlternation.run(profiles: [a, b], startingAt: a.id, prepare: { target in
                if sent >= 12 { throw Stop.done }
                if current != target.id { clock.advance(150); current = target.id }
                trace.append(("prepare", target.id, clock.date))
            }, runWindow: { profile, state in
                try await ThreadsLoop.run(state: state, yieldAtCycleRest: true, round: { _, _, _, _, _ in
                    clock.advance(240)
                    windowStart[profile.id] = state.start
                    sent += 1
                    return .init(submitted: true, readyForNext: true, message: "fixture")
                }, closeThreads: {}, event: { _ in }, plan: {
                    // Forty minutes apart: after both profiles had a turn, the phone has time to wait.
                    [.init(kind: .promotion, offset: 0, promotionNumber: 1), .init(kind: .ordinary, offset: 2400, promotionNumber: 1),
                     .init(kind: .promotion, offset: 4800, promotionNumber: 2)]
                }, cooldown: { 180 }, now: { clock.date }, sleep: { clock.advance(TimeInterval($0)) })
            }, stopSession: { profile in trace.append(("close", profile.id, clock.date)); return true }, event: { _ in },
               store: memory.store, turns: .fixed(15 * 60...15 * 60), browse: { profile, until in
                XCTAssertEqual(profile.id, current, "Only the profile already on the phone browses")
                if let start = windowStart[profile.id] {
                    XCTAssertLessThan(clock.date, start.addingTimeInterval(TimeInterval(ThreadsLoop.activeSeconds)),
                                      "No browsing once its window is over (four-hour rest)")
                }
                trace.append(("browse", profile.id, clock.date))
                clock.date = max(clock.date, until)
            }, now: { clock.date }, uptime: { clock.date.timeIntervalSince1970 }, sleepUntil: { clock.date = max(clock.date, $0) })
            XCTFail("Must stop")
        } catch Stop.done {}
        let browses = trace.indices.filter { trace[$0].0 == "browse" }
        XCTAssertFalse(browses.isEmpty, "Waits between turns are spent browsing")
        for index in browses {
            let next = trace[(index + 1)...].first { $0.0 != "browse" }
            XCTAssertEqual(next?.0, "close", "Threads is closed after browsing, before anything else")
            XCTAssertEqual(next?.1, trace[index].1)
        }
    }
}
