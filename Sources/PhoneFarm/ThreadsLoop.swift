import Foundation

/// An error the Threads loop must not retry: stop the loop and show it.
protocol ThreadsLoopStop: Error {}

enum ThreadsRunContext {
    @TaskLocal static var deadline: Date?
    /// Turn mode: no new comment starts after this time. A round that already started always finishes,
    /// so a profile is never switched while typing or sending.
    @TaskLocal static var turnEnd: Date?
}

@MainActor
enum ThreadsLoop {
    nonisolated static let promotionsPerCycle = 5
    nonisolated static let activeSeconds = 3 * 60 * 60
    nonisolated static let cycleRestSeconds = 4 * 60 * 60
    /// A failed round is retried after 1, 3 and 5 minutes, each time after `recover` restarted Threads.
    nonisolated static let retryDelays = [60, 180, 300]
    /// This many slots in a row failing every retry ends the 3-hour window early; the next cycle starts as usual.
    nonisolated static let failedSlotsBeforeRest = 3
    /// Turn mode: at most this many comments per visit (one, plus one more if its slot is due in time).
    nonisolated static let commentsPerTurn = 2

    struct Slot: Equatable, Codable {
        let kind: ThreadsCommentKind
        let offset: Int
        let promotionNumber: Int
    }

    struct Counts: Equatable, Codable {
        var promotions = 0
        var ordinary = 0
        var total: Int { promotions + ordinary }
        var label: String { "\(promotions)/5 giới thiệu · \(ordinary) thông thường" }
        mutating func record(_ kind: ThreadsCommentKind) {
            if kind == .promotion { promotions += 1 } else { ordinary += 1 }
        }
    }

    struct Round {
        let submitted: Bool
        let readyForNext: Bool
        let message: String
        /// False when Post may already have been tapped, so trying again could comment twice.
        var retryable = true
    }

    enum Event {
        case waiting(cycle: Int, counts: Counts, slot: Slot, until: Date)
        case starting(cycle: Int, counts: Counts, slot: Slot, deadline: Date)
        case submitted(cycle: Int, counts: Counts)
        case keepingOpen(cycle: Int, counts: Counts, until: Date)
        case finishingWindow(cycle: Int, counts: Counts, until: Date)
        case cycleResting(cycle: Int, counts: Counts, until: Date)
        case retrying(cycle: Int, counts: Counts, attempt: Int, of: Int, reason: String, until: Date)
        case skipped(cycle: Int, counts: Counts, reason: String)
        case windowAbandoned(cycle: Int, counts: Counts, reason: String)
    }

    struct LoopError: LocalizedError { let errorDescription: String? }
    struct WindowEnded: LocalizedError {
        var errorDescription: String? { "Đã hết khung 3 giờ, không gửi thêm bình luận." }
    }

    struct SliceEnded: Error, ThreadsLoopStop {}
    struct CycleRest: Error { let until: Date }
    /// Turn mode: this visit is over (its time is used up or its next comment is not due yet).
    struct TurnEnded: Error {}

    /// Kept per account while a runner visits other profiles. `onChange` runs after every change,
    /// so a runner can save it (SQLite) and resume after a crash or restart without sending a
    /// claimed slot again or cutting the four-hour rest short.
    final class State {
        var cycle = 1 { didSet { onChange?() } }
        var start: Date? { didSet { onChange?() } }
        var slots: [Slot] = [] { didSet { onChange?() } }
        var nextSlot = 0 { didSet { onChange?() } }
        var counts = Counts() { didSet { onChange?() } }
        var earliestNext = Date.distantPast { didSet { onChange?() } }
        var failedSlots = 0 { didSet { onChange?() } }
        var graceEnd: Date? { didSet { onChange?() } }
        var restUntil: Date? { didSet { onChange?() } }
        var onChange: (() -> Void)?

        struct Snapshot: Codable, Equatable {
            var cycle = 1
            var start: Date?
            var slots: [Slot] = []
            var nextSlot = 0
            var counts = Counts()
            var earliestNext = Date.distantPast
            var failedSlots = 0
            var graceEnd: Date?
            var restUntil: Date?
        }

        init() {}

        init(_ snapshot: Snapshot) {
            cycle = snapshot.cycle; start = snapshot.start; slots = snapshot.slots
            nextSlot = min(max(0, snapshot.nextSlot), snapshot.slots.count); counts = snapshot.counts
            earliestNext = snapshot.earliestNext; failedSlots = snapshot.failedSlots
            graceEnd = snapshot.graceEnd; restUntil = snapshot.restUntil
            // A saved window without its plan cannot resume safely; start a new one.
            if start != nil && slots.isEmpty { start = nil }
        }

        var snapshot: Snapshot {
            Snapshot(cycle: cycle, start: start, slots: slots, nextSlot: nextSlot, counts: counts, earliestNext: earliestNext,
                     failedSlots: failedSlots, graceEnd: graceEnd, restUntil: restUntil)
        }

        func beginIfNeeded(at date: Date, plan: () -> [Slot]) {
            guard start == nil else { return }
            // Plan and slots first: a save between these writes must never hold a start without a plan.
            slots = plan(); earliestNext = date; start = date
        }
    }

    nonisolated static func checkDeadline(_ deadline: Date?, now: Date = Date()) throws {
        try Task.checkCancellation()
        if let slice = ThreadsRunContext.deadline, now >= slice { throw SliceEnded() }
        if let deadline, now >= deadline { throw WindowEnded() }
    }

    /// Five 36-minute groups, each with one promotion and one or two ordinary replies.
    nonisolated static func makePlan(random: (ClosedRange<Int>) -> Int = { Int.random(in: $0) }) -> [Slot] {
        let groupSeconds = activeSeconds / promotionsPerCycle
        var result: [Slot] = []
        for group in 0..<promotionsPerCycle {
            let ordinary = random(1...2)
            precondition((1...2).contains(ordinary))
            let segment = groupSeconds / (ordinary + 1)
            let start = group * groupSeconds
            result.append(Slot(kind: .promotion, offset: start + random(0...120), promotionNumber: group + 1))
            for index in 1...ordinary {
                let jitter = random((-segment / 6)...(segment / 6))
                result.append(Slot(kind: .ordinary, offset: start + index * segment + jitter, promotionNumber: group + 1))
            }
        }
        return result
    }

    static func run(
        state suppliedState: State? = nil,
        yieldAtCycleRest: Bool = false,
        round: (Bool, Int, Int, ThreadsCommentKind, Date) async throws -> Round,
        closeThreads: () async throws -> Void,
        recover: (String) async -> Void = { _ in },
        event: (Event) -> Void,
        plan: () -> [Slot] = { makePlan() },
        cooldown: () -> Int = { Int.random(in: 180...300) },
        now: () -> Date = Date.init,
        sleep: (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws {
        let state = suppliedState ?? State()
        let turnEnd = ThreadsRunContext.turnEnd
        var sentThisTurn = 0
        func wait(until: Date) async throws {
            while now() < until {
                try checkDeadline(nil, now: now())
                try await sleep(min(60, max(1, Int(ceil(until.timeIntervalSince(now()))))))
            }
            try checkDeadline(nil, now: now())
        }
        while true {
            try checkDeadline(nil, now: now())
            state.beginIfNeeded(at: now(), plan: plan)
            let start = state.start!
            let cycle = state.cycle
            let deadline = start.addingTimeInterval(TimeInterval(activeSeconds))
            if let resume = state.restUntil {
                event(.cycleResting(cycle: cycle, counts: state.counts, until: resume))
                // A completed window can hand the phone to another account. Its own four-hour
                // rest continues on the wall clock while the other profile is active.
                if yieldAtCycleRest, now() < resume { throw CycleRest(until: resume) }
                try await wait(until: resume)
                state.cycle += 1; state.start = nil; state.slots = []; state.nextSlot = 0
                state.counts = Counts(); state.failedSlots = 0; state.restUntil = nil; state.graceEnd = nil
                continue
            }
            // Resumed after the window already ended (the app was off): its last comment was before
            // the deadline, so its rest counts from there, not from now.
            let resumedLate = now() >= deadline
            if let grace = state.graceEnd {
                if now() < grace {
                    event(.keepingOpen(cycle: cycle, counts: state.counts, until: grace))
                    try await wait(until: grace)
                }
                try? await closeThreads()
                state.graceEnd = nil
            }
            slots: while state.nextSlot < state.slots.count {
                let slot = state.slots[state.nextSlot]
                let scheduled = max(start.addingTimeInterval(TimeInterval(slot.offset)), state.earliestNext)
                guard scheduled < deadline, now() < deadline else { break }
                // Turn mode: start a comment only if it is due within this visit; otherwise hand the phone on.
                if let turnEnd, sentThisTurn >= commentsPerTurn || now() >= turnEnd || scheduled > turnEnd {
                    throw TurnEnded()
                }
                if now() < scheduled {
                    event(.waiting(cycle: cycle, counts: state.counts, slot: slot, until: scheduled))
                    try await wait(until: scheduled)
                }
                try checkDeadline(nil, now: now())
                // Claim before starting a round. An interrupted or unconfirmed send must never
                // repeat when this account is visited again.
                state.nextSlot += 1
                var succeeded: Round?
                var reason = ""
                for attempt in 0...retryDelays.count {
                    try checkDeadline(nil, now: now())
                    guard now() < deadline else { break slots }
                    event(.starting(cycle: cycle, counts: state.counts, slot: slot, deadline: deadline))
                    do {
                        let limit = min(deadline, ThreadsRunContext.deadline ?? deadline)
                        let result = try await round(true, cycle, state.counts.total + 1, slot.kind, limit)
                        if result.submitted { succeeded = result; break }
                        reason = result.message
                        if !result.retryable { break }
                    } catch is WindowEnded {
                        try checkDeadline(nil, now: now())
                        break slots
                    } catch let error as ThreadsLoopStop {
                        throw error
                    } catch {
                        try Task.checkCancellation()
                        reason = error.localizedDescription
                    }
                    guard attempt < retryDelays.count else { break }
                    let retryAt = now().addingTimeInterval(TimeInterval(retryDelays[attempt]))
                    guard retryAt < deadline else { break slots }
                    await recover(reason)
                    event(.retrying(cycle: cycle, counts: state.counts, attempt: attempt + 1, of: retryDelays.count, reason: reason, until: retryAt))
                    try await wait(until: retryAt)
                }
                guard succeeded != nil else {
                    state.failedSlots += 1
                    if state.failedSlots >= failedSlotsBeforeRest {
                        event(.windowAbandoned(cycle: cycle, counts: state.counts, reason: reason))
                        break slots
                    }
                    event(.skipped(cycle: cycle, counts: state.counts, reason: reason))
                    try? await closeThreads()
                    state.earliestNext = now().addingTimeInterval(TimeInterval(max(180, cooldown())))
                    continue
                }
                state.failedSlots = 0
                sentThisTurn += 1
                state.counts.record(slot.kind)
                event(.submitted(cycle: cycle, counts: state.counts))
                let finished = now()
                let graceEnd = finished.addingTimeInterval(60)
                state.graceEnd = graceEnd
                state.earliestNext = finished.addingTimeInterval(TimeInterval(max(180, cooldown())))
                event(.keepingOpen(cycle: cycle, counts: state.counts, until: graceEnd))
                try await wait(until: graceEnd)
                try? await closeThreads()
                state.graceEnd = nil
            }
            try? await closeThreads()
            if turnEnd != nil, now() < deadline {
                // Turn mode: nothing more to send in this window. It rests from its deadline, exactly as if
                // it had waited there, and another profile uses the phone meanwhile.
                state.restUntil = deadline.addingTimeInterval(TimeInterval(cycleRestSeconds))
                continue
            }
            if now() < deadline {
                event(.finishingWindow(cycle: cycle, counts: state.counts, until: deadline))
                try await wait(until: deadline)
            }
            state.restUntil = (resumedLate ? deadline : now()).addingTimeInterval(TimeInterval(cycleRestSeconds))
        }
    }
}
