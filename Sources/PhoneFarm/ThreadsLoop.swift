import Foundation

/// An error the Threads loop must not retry: stop the loop and show it.
protocol ThreadsLoopStop: Error {}

enum ThreadsRunContext {
    @TaskLocal static var deadline: Date?
    /// Turn mode: no new comment starts after this time. A round that already started always finishes,
    /// so a profile is never switched while typing or sending.
    @TaskLocal static var turnEnd: Date?
    /// Turns by comments: the visit hands the phone on after sending this many comments (`turnEnd` still bounds it).
    /// Its comments are due one gap apart instead of on the window's spread-out plan.
    @TaskLocal static var turnComments: Int?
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
    /// Time kept free for every promotion still due when the window runs late (one comment, its
    /// cooldown, and a turn shared with another profile). An ordinary reply that would eat into it is
    /// dropped, so a late window loses ordinary replies instead of its last promotions.
    nonisolated static let promotionReserveSeconds = 900
    /// Turn mode without an even spread (no browsing cap): at most this many comments per visit; the rest of
    /// the turn is spent browsing. Under `Policy.spreadsBrowsing` the turn's length is the only bound.
    nonisolated static let commentsPerTurn = 2
    /// When browsing is on, every wait inside the 3-hour window at least this long is spent scrolling the feed.
    nonisolated static let browseMinimumSeconds = 45
    /// Kept free before the next comment so a browsing pass never runs into it.
    nonisolated static let browseMarginSeconds = 15
    /// Each pass starts from new posts at the top, so the feed is refreshed every few minutes.
    nonisolated static let browsePassSeconds = 150...300
    /// After a pass that failed, wait this long before scrolling again.
    nonisolated static let browseRetrySeconds = 60

    /// How a profile's windows run. One profile on its own keeps the original plan (three-hour window,
    /// four-hour rest). Several profiles on one phone cap every window: at most `maxComments` comments and
    /// `maxBrowseSeconds` of feed browsing; reaching either ends the window and the rest starts right then.
    struct Policy: Equatable, Sendable {
        var activeSeconds: Int
        var restSeconds: Int
        var ordinaryPerPromotion: ClosedRange<Int>
        var maxComments: Int? = nil
        var maxBrowseSeconds: Int? = nil
        /// The pause after a comment before the next one, spent browsing in a rotation (its lower end is also the floor).
        var commentGapSeconds: ClosedRange<Int> = 180...300

        nonisolated static let single = Policy(activeSeconds: ThreadsLoop.activeSeconds, restSeconds: ThreadsLoop.cycleRestSeconds,
                                               ordinaryPerPromotion: 1...2)
        /// Profile rotation: 10 comments (5 promotions, each followed by one ordinary reply) and 35 minutes of
        /// browsing within at most two hours, then two hours of rest. About two minutes of browsing between comments,
        /// so one phone sends more comments in a day when it carries several profiles.
        nonisolated static let rotation = Policy(activeSeconds: 2 * 60 * 60, restSeconds: 2 * 60 * 60,
                                                 ordinaryPerPromotion: 1...1, maxComments: 10, maxBrowseSeconds: 35 * 60,
                                                 commentGapSeconds: 100...150)

        /// Both caps set (profile rotation): the browsing budget is shared out evenly between the comments still
        /// to send, so the window does not run out of browsing before its comments.
        var spreadsBrowsing: Bool { maxComments != nil && maxBrowseSeconds != nil }

        var windowLabel: String { Self.duration(activeSeconds) }
        var restLabel: String { Self.duration(restSeconds) }
        nonisolated static func duration(_ seconds: Int) -> String {
            seconds % 3600 == 0 ? "\(seconds / 3600) giờ" : "\(seconds / 60) phút"
        }
    }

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
        /// Threads showed "Posted": the upload is done, so nothing has to wait for it any more.
        var postConfirmed = false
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
        /// Running late: an ordinary reply was dropped to leave time for the promotions still due.
        case ordinaryDropped(cycle: Int, counts: Counts, promotionsLeft: Int)
        /// A browsing pass failed; the wait goes on and scrolling is tried again at `retryAt`.
        case browseFailed(reason: String, retryAt: Date)
        /// The window reached a cap of its policy (comments or browsing time); it rests until `until`.
        case limitReached(cycle: Int, counts: Counts, reason: String, until: Date)
        /// Turn mode: nothing more to send in this turn; the profile keeps the phone (browsing) until `until`.
        case finishingTurn(cycle: Int, counts: Counts, until: Date)
    }

    struct LoopError: LocalizedError { let errorDescription: String? }
    struct WindowEnded: LocalizedError {
        var errorDescription: String? { "Đã hết khung 3 giờ, không gửi thêm bình luận." }
    }

    struct SliceEnded: Error, ThreadsLoopStop {}
    struct BrowseReturnedEarly: LocalizedError {
        var errorDescription: String? { "lượt lướt kết thúc ngay khi vừa bắt đầu" }
    }
    struct CycleRest: Error { let until: Date }
    /// A window reached a cap of its policy: it ends now and its rest starts.
    struct WindowLimit: Error { let reason: String }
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
        /// Seconds of feed browsing in this window (capped by `Policy.maxBrowseSeconds`).
        var browsedSeconds = 0 { didSet { onChange?() } }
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
            /// Optional so schedules saved before browsing was counted still load.
            var browsedSeconds: Int? = nil
        }

        init() {}

        init(_ snapshot: Snapshot) {
            cycle = snapshot.cycle; start = snapshot.start; slots = snapshot.slots
            nextSlot = min(max(0, snapshot.nextSlot), snapshot.slots.count); counts = snapshot.counts
            earliestNext = snapshot.earliestNext; failedSlots = snapshot.failedSlots
            graceEnd = snapshot.graceEnd; restUntil = snapshot.restUntil; browsedSeconds = max(0, snapshot.browsedSeconds ?? 0)
            // A saved window without its plan cannot resume safely; start a new one.
            if start != nil && slots.isEmpty { start = nil }
        }

        var snapshot: Snapshot {
            Snapshot(cycle: cycle, start: start, slots: slots, nextSlot: nextSlot, counts: counts, earliestNext: earliestNext,
                     failedSlots: failedSlots, graceEnd: graceEnd, restUntil: restUntil, browsedSeconds: browsedSeconds)
        }

        func beginIfNeeded(at date: Date, plan: () -> [Slot]) {
            guard start == nil else { return }
            // Plan and slots first: a save between these writes must never hold a start without a plan.
            slots = plan(); earliestNext = date; start = date
        }
    }

    /// Even spread: the browsing this window still has, divided by the comments it still has to send (nil without
    /// both caps or when nothing is left to send). Each comment is preceded by at most this much browsing.
    static func browseShare(_ state: State, policy: Policy) -> TimeInterval? {
        guard policy.spreadsBrowsing, let cap = policy.maxComments, let budget = policy.maxBrowseSeconds else { return nil }
        let commentsLeft = min(cap - state.counts.total, state.slots.count - state.nextSlot)
        guard commentsLeft > 0 else { return nil }
        return TimeInterval(max(0, budget - state.browsedSeconds)) / TimeInterval(commentsLeft)
    }

    /// When the next slot's comment may start: its planned time, or under an even spread as soon as its share of
    /// browsing (counted from `now`) is done, whichever is first, and never before the cooldown after the last one.
    static func dueDate(_ state: State, start: Date, slot: Slot, policy: Policy, now: Date) -> Date {
        let planned = max(start.addingTimeInterval(TimeInterval(slot.offset)), state.earliestNext)
        guard let share = browseShare(state, policy: policy) else { return planned }
        return max(state.earliestNext, min(planned, now.addingTimeInterval(share)))
    }

    nonisolated static func checkDeadline(_ deadline: Date?, now: Date = Date()) throws {
        try Task.checkCancellation()
        if let slice = ThreadsRunContext.deadline, now >= slice { throw SliceEnded() }
        if let deadline, now >= deadline { throw WindowEnded() }
    }

    /// Five groups over the window (36 minutes each for one profile, 24 in a rotation), each with one
    /// promotion and its ordinary replies (one or two alone, one in a rotation), never more than `maxComments`.
    nonisolated static func makePlan(policy: Policy = .single, random: (ClosedRange<Int>) -> Int = { Int.random(in: $0) }) -> [Slot] {
        let groupSeconds = policy.activeSeconds / promotionsPerCycle
        var result: [Slot] = []
        for group in 0..<promotionsPerCycle {
            let ordinary = random(policy.ordinaryPerPromotion)
            precondition(policy.ordinaryPerPromotion.contains(ordinary))
            let segment = groupSeconds / (ordinary + 1)
            let start = group * groupSeconds
            result.append(Slot(kind: .promotion, offset: start + random(0...120), promotionNumber: group + 1))
            for index in 1...ordinary {
                let jitter = random((-segment / 6)...(segment / 6))
                result.append(Slot(kind: .ordinary, offset: start + index * segment + jitter, promotionNumber: group + 1))
            }
        }
        return policy.maxComments.map { Array(result.prefix($0)) } ?? result
    }

    /// Spends a wait scrolling the feed: `pass` browses for the given seconds, in passes of a few minutes,
    /// and only the last stretch before `until` is slept. A failed pass is reported through `failed` and
    /// tried again a minute later; a `ThreadsLoopStop` or cancellation ends the wait.
    static func browseWait(
        until: Date,
        pass: (Int) async throws -> Void,
        failed: (String, Date) -> Void,
        passSeconds: () -> Int = { Int.random(in: browsePassSeconds) },
        now: () -> Date = Date.init,
        sleep: (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws {
        func wait(until: Date) async throws {
            while now() < until {
                try checkDeadline(nil, now: now())
                try await sleep(min(60, max(1, Int(ceil(until.timeIntervalSince(now()))))))
            }
            try checkDeadline(nil, now: now())
        }
        while true {
            try checkDeadline(nil, now: now())
            let end = min(until, ThreadsRunContext.deadline ?? until)
            let remaining = Int(end.timeIntervalSince(now()))
            guard remaining >= browseMinimumSeconds else { break }
            let began = now()
            do {
                try await pass(min(passSeconds(), remaining - browseMarginSeconds))
                // A pass that returned at once did not browse; do not spin on it.
                if now().timeIntervalSince(began) < 10 { throw BrowseReturnedEarly() }
            } catch let error as ThreadsLoopStop {
                throw error
            } catch {
                try Task.checkCancellation()
                let retryAt = min(until, now().addingTimeInterval(TimeInterval(browseRetrySeconds)))
                failed(error.localizedDescription, retryAt)
                try await wait(until: retryAt)
            }
        }
        try await wait(until: until)
    }

    static func run(
        state suppliedState: State? = nil,
        policy: Policy = .single,
        yieldAtCycleRest: Bool = false,
        round: (Bool, Int, Int, ThreadsCommentKind, Date) async throws -> Round,
        closeThreads: () async throws -> Void,
        recover: (String) async -> Void = { _ in },
        browse: ((Int) async throws -> Void)? = nil,
        event: (Event) -> Void,
        plan suppliedPlan: (() -> [Slot])? = nil,
        cooldown: (() -> Int)? = nil,
        browsePass: () -> Int = { Int.random(in: browsePassSeconds) },
        now: () -> Date = Date.init,
        sleep: (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws {
        let state = suppliedState ?? State()
        let plan = suppliedPlan ?? { makePlan(policy: policy) }
        let turnEnd = ThreadsRunContext.turnEnd
        let turnComments = ThreadsRunContext.turnComments
        var sentThisTurn = 0
        /// The pause before the next comment: within `policy.commentGapSeconds` (3–5 minutes alone, about 2 in a
        /// rotation), but under an even spread never longer than the next comment's share of browsing (the pause is
        /// spent on the feed and would eat the budget).
        func gap() -> TimeInterval {
            let floor = TimeInterval(policy.commentGapSeconds.lowerBound)
            var seconds = max(floor, TimeInterval(cooldown?() ?? Int.random(in: policy.commentGapSeconds)))
            if let share = browseShare(state, policy: policy) { seconds = min(seconds, max(floor, share)) }
            return seconds
        }
        func wait(until: Date) async throws {
            while now() < until {
                try checkDeadline(nil, now: now())
                try await sleep(min(60, max(1, Int(ceil(until.timeIntervalSince(now()))))))
            }
            try checkDeadline(nil, now: now())
        }
        /// A wait inside the active window. With `browse` (the profile-rotation runs) the feed is scrolled
        /// in passes of a few minutes and only the last stretch before the next comment is slept;
        /// without it Threads stays closed and the loop just sleeps.
        /// Under a browsing cap, only the time actually spent in passes counts; once too little is left for a
        /// pass the window ends (`WindowLimit`).
        func idle(until: Date) async throws {
            guard let browse else { return try await wait(until: until) }
            while now() < until {
                let left = policy.maxBrowseSeconds.map { $0 - state.browsedSeconds }
                if let left, left < browseMinimumSeconds {
                    throw WindowLimit(reason: "đã lướt đủ \(Policy.duration(policy.maxBrowseSeconds!))")
                }
                let end = left.map { min(until, now().addingTimeInterval(TimeInterval($0))) } ?? until
                try await browseWait(until: end, pass: { seconds in
                    let began = now()
                    defer { state.browsedSeconds += max(0, Int(now().timeIntervalSince(began).rounded())) }
                    try await browse(seconds)
                }, failed: { event(.browseFailed(reason: $0, retryAt: $1)) }, passSeconds: browsePass, now: now, sleep: sleep)
            }
        }
        while true {
          do {
            try checkDeadline(nil, now: now())
            state.beginIfNeeded(at: now(), plan: plan)
            let start = state.start!
            let cycle = state.cycle
            let deadline = start.addingTimeInterval(TimeInterval(policy.activeSeconds))
            if let resume = state.restUntil {
                event(.cycleResting(cycle: cycle, counts: state.counts, until: resume))
                // A completed window can hand the phone to another account. Its own four-hour
                // rest continues on the wall clock while the other profile is active.
                if yieldAtCycleRest, now() < resume { throw CycleRest(until: resume) }
                try await wait(until: resume)
                state.cycle += 1; state.start = nil; state.slots = []; state.nextSlot = 0
                state.counts = Counts(); state.failedSlots = 0; state.restUntil = nil; state.graceEnd = nil; state.browsedSeconds = 0
                continue
            }
            // Resumed after the window already ended (the app was off): its last comment was before
            // the deadline, so its rest counts from there, not from now.
            let resumedLate = now() >= deadline
            if let grace = state.graceEnd {
                if now() < grace {
                    event(.keepingOpen(cycle: cycle, counts: state.counts, until: grace))
                    try await idle(until: grace)
                }
                if browse == nil { try? await closeThreads() }
                state.graceEnd = nil
            }
            slots: while state.nextSlot < state.slots.count {
                if let cap = policy.maxComments, state.counts.total >= cap { throw WindowLimit(reason: "đã đủ \(cap) bình luận") }
                // Turns by comments: this visit has sent its share; the phone goes to the next profile.
                if let turnComments, sentThisTurn >= turnComments { throw TurnEnded() }
                let slot = state.slots[state.nextSlot]
                // Turns by comments send back to back, one gap apart: the queue, not the plan, spaces the visits.
                let scheduled = turnComments != nil ? max(state.earliestNext, start)
                    : dueDate(state, start: start, slot: slot, policy: policy, now: now())
                guard scheduled < deadline, now() < deadline else { break }
                if slot.kind == .ordinary {
                    let promotionsLeft = state.slots[(state.nextSlot + 1)...].filter { $0.kind == .promotion }.count
                    let timeLeft = deadline.timeIntervalSince(max(scheduled, now()))
                    if promotionsLeft > 0, timeLeft < TimeInterval((promotionsLeft + 1) * promotionReserveSeconds) {
                        state.nextSlot += 1
                        event(.ordinaryDropped(cycle: cycle, counts: state.counts, promotionsLeft: promotionsLeft))
                        continue
                    }
                }
                // Turn mode: the profile keeps the phone until its turn ends. It starts a comment only if it is
                // due within the turn (and, without an even spread, the turn has not sent `commentsPerTurn` yet);
                // otherwise it browses until the end of the turn and that comment waits for its next visit.
                if let turnEnd {
                    if now() >= turnEnd { throw TurnEnded() }
                    if (sentThisTurn >= commentsPerTurn && !policy.spreadsBrowsing) || scheduled > turnEnd {
                        event(.finishingTurn(cycle: cycle, counts: state.counts, until: turnEnd))
                        try await idle(until: turnEnd)
                        throw TurnEnded()
                    }
                }
                if now() < scheduled {
                    event(.waiting(cycle: cycle, counts: state.counts, slot: slot, until: scheduled))
                    try await idle(until: scheduled)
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
                    try await idle(until: retryAt)
                }
                guard succeeded != nil else {
                    state.failedSlots += 1
                    if state.failedSlots >= failedSlotsBeforeRest {
                        event(.windowAbandoned(cycle: cycle, counts: state.counts, reason: reason))
                        break slots
                    }
                    event(.skipped(cycle: cycle, counts: state.counts, reason: reason))
                    try? await closeThreads()
                    state.earliestNext = now().addingTimeInterval(gap())
                    continue
                }
                state.failedSlots = 0
                sentThisTurn += 1
                state.counts.record(slot.kind)
                event(.submitted(cycle: cycle, counts: state.counts))
                let finished = now()
                state.earliestNext = finished.addingTimeInterval(gap())
                // While browsing: once Threads said "Posted", go straight on (browse, or end the turn).
                if browse != nil, succeeded?.postConfirmed == true { continue }
                let graceEnd = finished.addingTimeInterval(60)
                state.graceEnd = graceEnd
                // Otherwise Threads is never closed within a minute of Post, so an upload is not cut short.
                // While browsing, that minute is spent on the feed and Threads stays open afterwards too.
                event(.keepingOpen(cycle: cycle, counts: state.counts, until: graceEnd))
                try await idle(until: graceEnd)
                if browse == nil { try? await closeThreads() }
                state.graceEnd = nil
            }
            // While browsing, Threads stays open for the rest of the window and closes when it ends.
            if browse == nil || turnEnd != nil { try? await closeThreads() }
            if policy.maxComments != nil, now() < deadline {
                // A capped window with nothing left to send is over: its rest starts now.
                let until = now().addingTimeInterval(TimeInterval(policy.restSeconds))
                event(.limitReached(cycle: cycle, counts: state.counts, reason: "hết bình luận của khung", until: until))
                state.restUntil = until
                continue
            }
            if turnEnd != nil, now() < deadline {
                // Turn mode: nothing more to send in this window. It rests from its deadline, exactly as if
                // it had waited there, and another profile uses the phone meanwhile.
                state.restUntil = deadline.addingTimeInterval(TimeInterval(policy.restSeconds))
                continue
            }
            if now() < deadline {
                event(.finishingWindow(cycle: cycle, counts: state.counts, until: deadline))
                try await idle(until: deadline)
                // Threads is closed for the whole four-hour rest.
                if browse != nil { try? await closeThreads() }
            }
            state.restUntil = (resumedLate ? deadline : now()).addingTimeInterval(TimeInterval(policy.restSeconds))
          } catch let limit as WindowLimit {
            // A cap of the policy was reached: Threads closes and the rest starts now, not at the deadline.
            state.graceEnd = nil
            let until = now().addingTimeInterval(TimeInterval(policy.restSeconds))
            state.restUntil = until
            event(.limitReached(cycle: state.cycle, counts: state.counts, reason: limit.reason, until: until))
            try? await closeThreads()
          }
        }
    }
}
