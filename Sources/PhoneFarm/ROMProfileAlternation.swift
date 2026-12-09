import Foundation

/// Two or more profiles share one phone. Every profile keeps its own Threads schedule under `policy`
/// (the app runs rotations with `.rotation`: at most 10 comments and 35 minutes of browsing in a window of
/// at most two hours, then two hours of rest from the moment a cap is reached).
///
/// - Rest windows (`turns == nil`): a profile keeps the phone for its whole window; the phone goes
///   to the profile that has waited longest.
/// - Turns (`turns` set): a profile keeps the phone for one turn, its length drawn for every visit
///   (`ROMProfileRotation.TurnLength`: by default longer when fewer profiles may run, and never short next
///   to the measured switch time). In its turn it browses and comments by turns: under the rotation policy the
///   window's browsing is shared out evenly between the comments still to send (`ThreadsLoop.browseShare`); a
///   turn ends only between comments, never while typing or sending.
///   The next turn goes to a profile whose rest is over (a fresh window) first, then one with a comment
///   due; between those, the one that waited longest. A profile with too little of its window left to be
///   worth a switch ends that window instead.
/// - Turns by comments (`TurnLength.byComments`, the default): a visit sends 3–4 comments about two minutes
///   apart, then the phone goes to whoever is due first. A new window starts no sooner than
///   `ROMProfileRotation.windowSpacing` after the latest window start, so the windows (and their rests) spread
///   over the cycle; a profile that had the phone in the last `revisitSeconds` goes after any other that can work.
///   A profile added later simply takes the next free start; the others keep their times.
@MainActor
enum ROMProfileAlternation {
    struct SelectionError: LocalizedError {
        var errorDescription: String? { "Chế độ theo ca nghỉ cần ít nhất hai profile, mỗi profile có proxy riêng." }
    }

    struct AllDisabled: LocalizedError, ThreadsLoopStop {
        let reasons: [String]
        var errorDescription: String? {
            "Mọi profile đã chọn đều đã tắt (lỗi \(ROMProfileSchedule.failuresBeforeDisable) lần liên tiếp hoặc cần xác minh tài khoản). "
                + reasons.joined(separator: " · ")
        }
    }

    /// Two different profiles failing back to back points at the phone or its network, not one account.
    struct RepeatedFailures: LocalizedError, ThreadsLoopStop {
        let first: String
        let second: String
        var errorDescription: String? {
            "Hai profile khác nhau lỗi liên tiếp nên có thể điện thoại hoặc mạng đang có vấn đề; đã dừng cả luồng. "
                + "\(first) · \(second)"
        }
    }

    static func run(
        profiles: [ROMProfile], startingAt id: String?,
        prepare: @escaping @MainActor (ROMProfile) async throws -> Void,
        runWindow: @escaping @MainActor (ROMProfile, ThreadsLoop.State) async throws -> Void,
        stopSession: @escaping @MainActor @Sendable (ROMProfile) async -> Bool,
        event: @escaping @MainActor (ROMProfileRotation.Status) -> Void,
        store: ROMProfileSchedule.Store = .memory,
        classify: @escaping @MainActor (Error) -> ROMProfileSchedule.FailureScope = { _ in .device },
        schedule: @escaping @MainActor ([ROMProfileSchedule.Entry]) -> Void = { _ in },
        notice: @escaping @MainActor (ROMProfile, String) -> Void = { _, _ in },
        /// Not a problem, only worth logging: a cap reached between turns, a window ended as too short to switch for.
        info: @escaping @MainActor (ROMProfile, String) -> Void = { _, _ in },
        turns: ROMProfileRotation.TurnLength? = nil,
        policy: ThreadsLoop.Policy = .single,
        /// Fills a wait with the profile the phone is on: scroll its feed until the date, then return.
        browse: (@MainActor (ROMProfile, Date) async throws -> Void)? = nil,
        now: @escaping @MainActor () -> Date = { Date() },
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleepUntil: @escaping @MainActor (Date) async throws -> Void = { until in
            while Date() < until {
                try await Task.sleep(for: .seconds(min(60, max(0, until.timeIntervalSinceNow))))
            }
            try Task.checkCancellation()
        }
    ) async throws {
        // Turns also run one profile alone (same caps and rests, no switching); rest windows need two.
        let minimum = turns == nil ? 2 : 1
        guard profiles.count >= minimum else { throw SelectionError() }
        let targets = try ROMProfileRotation.ordered(profiles, startingAt: id, minimum: minimum)
        var records: [String: ROMProfileSchedule.Record] = [:]
        var states: [String: ThreadsLoop.State] = [:]
        var activeID: String?
        var preparingID: String?
        let mode: ROMProfileRotation.Mode = turns == nil ? .restWindows : .turns

        /// When this profile's next comment is due (turn mode). A new window starts on arrival. Under an even
        /// spread its share of browsing is done on the phone, so it is due once its cooldown has passed.
        func nextDue(_ state: ThreadsLoop.State) -> Date {
            if let rest = state.restUntil { return rest }
            guard let start = state.start, state.nextSlot < state.slots.count else { return .distantPast }
            let planned = max(start.addingTimeInterval(TimeInterval(state.slots[state.nextSlot].offset)), state.earliestNext)
            return policy.spreadsBrowsing ? max(state.earliestNext, min(planned, now())) : planned
        }
        /// Turn mode: a window with nothing left to send before its deadline rests from that deadline now,
        /// instead of costing a profile switch just to find that out.
        func closeFinishedWindows() {
            guard turns != nil else { return }
            for state in states.values where state.restUntil == nil && state.graceEnd == nil {
                guard let start = state.start else { continue }
                let deadline = start.addingTimeInterval(TimeInterval(policy.activeSeconds))
                let next = state.nextSlot < state.slots.count ? nextDue(state) : deadline
                if next >= deadline || now() >= deadline {
                    state.restUntil = deadline.addingTimeInterval(TimeInterval(policy.restSeconds))
                }
            }
        }

        /// Turning a profile back on rewrites its saved health; pick that up without restarting.
        func reloadEnabled() {
            for profile in targets where records[profile.id]!.health.disabled {
                if let saved = store.load(profile.id)?.health, !saved.disabled { records[profile.id]!.health = saved }
            }
        }
        func publish() {
            reloadEnabled() // Otherwise a refresh would show a profile just turned back on as off again.
            let today = ROMProfileSchedule.dayKey(now())
            schedule(targets.map { profile in
                let record = records[profile.id]!, state = states[profile.id]!, health = record.health
                let phase: ROMProfileSchedule.Entry.Phase
                if health.disabled { phase = .disabled }
                else if preparingID == profile.id { phase = .preparing }
                else if activeID == profile.id { phase = .active }
                else if let retry = health.retryAt, retry > now() { phase = .retrying(at: retry) }
                else if let rest = state.restUntil, rest > now() { phase = .resting(until: rest) }
                else if turns != nil, nextDue(state) > now() { phase = .waiting(until: nextDue(state)) }
                else { phase = .ready }
                let windowEnds = state.restUntil == nil ? state.start.map { $0.addingTimeInterval(TimeInterval(policy.activeSeconds)) } : nil
                return .init(id: profile.id, name: profile.name, userID: profile.userID, phase: phase, cycle: state.cycle,
                             counts: state.counts, commentsToday: record.day == today ? record.commentsToday : 0, health: health,
                             browsedSeconds: state.browsedSeconds, windowEnds: windowEnds)
            })
        }
        func save(_ profile: ROMProfile) {
            store.save(profile.id, records[profile.id]!)
            publish()
        }
        for profile in targets {
            let record = store.load(profile.id) ?? ROMProfileSchedule.Record()
            let state = ThreadsLoop.State(record.state)
            records[profile.id] = record
            states[profile.id] = state
            state.onChange = { [weak state] in
                guard let state else { return }
                records[profile.id] = ROMProfileSchedule.counting(records[profile.id]!, newState: state.snapshot, at: now())
                save(profile)
            }
        }
        publish()
        defer { for state in states.values { state.onChange = nil } } // Each closure holds `states`.

        var currentID = id
        var preparation: TimeInterval = 180 // Conservative initial estimate, then measured + 30s margin.
        var lastFinished: String?
        var lastFailure: (id: String, reason: String)?
        func ready(_ profile: ROMProfile) -> Date {
            let health = records[profile.id]!.health, state = states[profile.id]!
            var due = turns == nil ? state.restUntil ?? .distantPast : nextDue(state)
            if turns?.comments != nil {
                let others = targets.filter { $0.id != profile.id && !records[$0.id]!.health.disabled }
                if state.start == nil || state.restUntil != nil {
                    // A fresh window waits for its place in the cycle: spaced from the latest window start on the phone.
                    let spacing = ROMProfileRotation.windowSpacing(policy: policy, profiles: others.count + 1)
                    if let latest = targets.compactMap({ states[$0.id]!.start }).max() {
                        due = max(due, latest.addingTimeInterval(spacing))
                    }
                }
            }
            return max(due, health.retryAt ?? .distantPast)
        }
        /// By comments: a profile with an open window that had the phone less than `revisitSeconds` ago. It goes
        /// after any other profile that can work now, and goes on itself only when nobody else can.
        func justVisited(_ profile: ROMProfile) -> Bool {
            guard turns?.comments != nil, let last = records[profile.id]!.lastVisit else { return false }
            return now().timeIntervalSince(last) < ROMProfileRotation.revisitSeconds
        }
        /// A window cut off by a restart: it resumes first, before its deadline passes unused. Turns pick
        /// by the next due comment instead, which already serves an overdue window first.
        func hasOpenWindow(_ profile: ROMProfile) -> Bool {
            guard turns == nil else { return false }
            let state = states[profile.id]!
            guard let start = state.start, state.restUntil == nil else { return false }
            return start.addingTimeInterval(TimeInterval(policy.activeSeconds)) > now()
        }
        /// Browsing this window may still use (nil: no cap).
        func browseLeft(_ state: ThreadsLoop.State) -> TimeInterval? {
            policy.maxBrowseSeconds.map { TimeInterval($0 - state.browsedSeconds) }
        }
        /// Turn mode's queue: a profile whose rest is over (a fresh window) first, then one with a comment
        /// due; between equals, the one that has gone longest without the phone.
        func turnOrder(_ profile: ROMProfile) -> (Int, Date, Date) {
            let state = states[profile.id]!
            // By comments: whoever has been due longest (fresh windows are already spaced by `ready`).
            if turns?.comments != nil {
                return (justVisited(profile) ? 1 : 0, ready(profile), records[profile.id]!.lastVisit ?? .distantPast)
            }
            let fresh = state.start == nil || state.restUntil != nil
            return (fresh ? 0 : 1, records[profile.id]!.lastVisit ?? .distantPast, ready(profile))
        }
        /// How long this profile could still use the phone if it got it at `date`: until its window's deadline
        /// (`byDeadline`) or its browsing cap, whichever comes first. A profile whose rest is over starts a full window.
        func usableSeconds(_ profile: ROMProfile, at date: Date) -> (seconds: TimeInterval, byDeadline: Bool) {
            let state = states[profile.id]!
            guard let start = state.start, state.restUntil == nil else { return (.infinity, false) }
            let left = start.addingTimeInterval(TimeInterval(policy.activeSeconds)).timeIntervalSince(date)
            let browsing = browseLeft(state) ?? .infinity
            return (min(left, browsing), left <= browsing)
        }
        func visited(_ profile: ROMProfile) {
            records[profile.id]!.lastVisit = now()
            save(profile)
        }
        func close(_ profile: ROMProfile) async throws {
            let closed = await Task.detached { @MainActor in await stopSession(profile) }.value
            guard closed else { throw ROMProfileRotation.RotationError.couldNotStop }
        }
        /// The profile the phone is on, if it may browse while waiting: still inside its window (never during
        /// its rest), not locked, and with browsing time left under the policy.
        func browsable() -> ROMProfile? {
            guard browse != nil, let current = targets.first(where: { $0.id == currentID }) else { return nil }
            let health = records[current.id]!.health, state = states[current.id]!
            guard !health.disabled, (health.retryAt ?? .distantPast) <= now(), state.restUntil == nil,
                  let start = state.start, now() < start.addingTimeInterval(TimeInterval(policy.activeSeconds)) else { return nil }
            if let left = browseLeft(state), left < TimeInterval(ThreadsLoop.browseMinimumSeconds) + reserve(state) { return nil }
            return current
        }
        /// By comments: browsing kept back for the gaps before the comments this window still has to send, so waiting
        /// between turns never uses up the window's browsing before its comments.
        func reserve(_ state: ThreadsLoop.State) -> TimeInterval {
            guard turns?.comments != nil, let cap = policy.maxComments else { return 0 }
            let left = max(0, min(cap - state.counts.total, state.slots.count - state.nextSlot))
            return TimeInterval(left * policy.commentGapSeconds.upperBound)
        }
        /// A failure that belongs to one profile (its proxy, its apps): close its Threads, lock it for an
        /// hour (off after three in a row) and let another profile take the phone. Two different profiles
        /// failing back to back points at the phone or its network, so that stops everything.
        func lock(_ target: ROMProfile, _ error: Error) async throws {
            currentID = nil
            var health = records[target.id]!.health
            if error is ThreadsVerificationRequired {
                // The account itself is held by Threads: off at once, and not a sign that the phone is failing.
                health.failures += 1
                health.disabled = true
                health.retryAt = nil
                health.reason = error.localizedDescription
                records[target.id]!.health = health
                save(target)
                try await close(target)
                notice(target, "\(target.name) cần xác minh tài khoản nên đã bỏ khỏi luồng chạy và sẽ được xoá: \(error.localizedDescription)")
                return
            }
            health.failures += 1
            health.reason = error.localizedDescription
            if health.failures >= ROMProfileSchedule.failuresBeforeDisable {
                health.disabled = true
                health.retryAt = nil
            } else {
                health.retryAt = now().addingTimeInterval(ROMProfileSchedule.retrySeconds)
            }
            records[target.id]!.health = health
            save(target) // Before closing: if closing fails and everything stops, the lock is still kept.
            try await close(target)
            notice(target, health.disabled
                   ? "\(target.name) lỗi \(health.failures) lần liên tiếp nên đã tắt: \(error.localizedDescription)"
                   : "\(target.name) tạm khóa đến \(ROMProfileSchedule.Entry.time(health.retryAt!)): \(error.localizedDescription)")
            if let lastFailure, lastFailure.id != target.id {
                let other = targets.first { $0.id == lastFailure.id }?.name ?? "Profile khác"
                throw RepeatedFailures(first: "\(other): \(lastFailure.reason)",
                                       second: "\(target.name): \(error.localizedDescription)")
            }
            lastFailure = (target.id, error.localizedDescription)
        }
        while true {
            try Task.checkCancellation()
            closeFinishedWindows()
            publish() // Also picks up profiles turned back on.
            let usable = targets.filter { !records[$0.id]!.health.disabled }
            guard !usable.isEmpty else {
                throw AllDisabled(reasons: targets.map { "\($0.name): \(records[$0.id]!.health.reason ?? "lỗi")" })
            }
            // Prefer whoever has waited longest after a window; if all are resting or locked, take the
            // earliest ready one and leave the physical phone alone until its preparation is due.
            let eligible = usable.filter { ready($0) <= now() }
            let picked = turns == nil
                ? eligible.first(where: hasOpenWindow) ?? eligible.filter { $0.id != lastFinished }.min(by: { ready($0) < ready($1) })
                : eligible.min(by: { turnOrder($0) < turnOrder($1) })
            let target = picked ?? eligible.first ?? usable.min(by: { ready($0) < ready($1) })!
            let next = usable.filter { $0.id != target.id }.min(by: { ready($0) < ready($1) }) ?? target
            let changesUser = currentID != target.id
            if turns != nil, changesUser {
                // A switch costs `preparation`. A window with only a few minutes left would spend about as long
                // switching as running: it ends now and rests, and the phone goes to another profile.
                let arrival = max(now().addingTimeInterval(preparation), ready(target))
                let (left, byDeadline) = usableSeconds(target, at: arrival)
                if left < ROMProfileRotation.worthwhilePerSwitchTime * preparation {
                    let state = states[target.id]!
                    // Near its deadline it rests from the deadline, as if it had waited there; with its browsing
                    // used up the cap is as good as reached, so the rest starts now.
                    let deadline = state.start!.addingTimeInterval(TimeInterval(policy.activeSeconds))
                    state.graceEnd = nil
                    state.restUntil = (byDeadline ? max(deadline, now()) : now()).addingTimeInterval(TimeInterval(policy.restSeconds))
                    info(target, "\(target.name) chỉ còn \(max(0, Int(left / 60))) phút dùng được trong khung này, không đáng đổi profile "
                         + "(đổi mất khoảng \(Int((preparation / 60).rounded(.up))) phút): kết thúc khung, nghỉ \(policy.restLabel) đến \(ROMProfileSchedule.Entry.time(state.restUntil!))")
                    continue
                }
            }
            let prepareAt = ready(target).addingTimeInterval(-(changesUser ? preparation : 0))
            if now() < prepareAt {
                let current = targets.first { $0.id == currentID } ?? target
                event(.init(profile: current, next: target, switchAt: nil, mode: mode,
                            wakeAt: prepareAt, preparationSeconds: preparation))
                publish()
                if let browse, let idle = browsable() {
                    // Instead of a closed Threads, the profile on the phone scrolls its feed until it is time
                    // to prepare the next one; Threads is closed again before any switch. This counts against
                    // its browsing cap; once that is used up its window ends and its rest starts.
                    let idleState = states[idle.id]!
                    let left = browseLeft(idleState).map { $0 - reserve(idleState) }
                    let until = left.map { min(prepareAt, now().addingTimeInterval($0)) } ?? prepareAt
                    let began = now()
                    func countBrowsing() {
                        idleState.browsedSeconds += max(0, Int(now().timeIntervalSince(began).rounded()))
                        if let left = browseLeft(idleState), left < TimeInterval(ThreadsLoop.browseMinimumSeconds), idleState.restUntil == nil {
                            idleState.restUntil = now().addingTimeInterval(TimeInterval(policy.restSeconds))
                            info(idle, "\(idle.name) đã lướt đủ \(ThreadsLoop.Policy.duration(policy.maxBrowseSeconds ?? 0)) trong khung này, nghỉ \(policy.restLabel) đến \(ROMProfileSchedule.Entry.time(idleState.restUntil!))")
                        }
                    }
                    do {
                        try await browse(idle, until)
                        countBrowsing()
                        visited(idle)
                        try await close(idle)
                    } catch {
                        countBrowsing()
                        visited(idle)
                        try? await close(idle)
                        if error is CancellationError || Task.isCancelled || classify(error) != .profile { throw error }
                        try await lock(idle, error)
                    }
                } else {
                    try await sleepUntil(prepareAt)
                }
                continue // Recalculate after sleep/wake or a clock correction.
            }
            event(.init(profile: target, next: next, switchAt: nil, mode: mode,
                        preparationSeconds: preparation))
            preparingID = target.id
            publish()
            let began = uptime()
            do {
                try await prepare(target)
            } catch {
                preparingID = nil
                if error is CancellationError || Task.isCancelled || classify(error) != .profile {
                    publish()
                    throw error
                }
                // The switch may or may not have happened. Make sure nothing runs for this account,
                // lock only this profile, and let the next one take the phone.
                try await lock(target, error)
                continue
            }
            preparingID = nil
            lastFailure = nil
            if records[target.id]!.health != ROMProfileSchedule.Health() {
                records[target.id]!.health = ROMProfileSchedule.Health()
                save(target)
            }
            if changesUser { preparation = max(preparation, max(0, uptime() - began) + 30) }
            currentID = target.id
            try Task.checkCancellation()
            // Switching may finish early. This account still cannot post before its own rest ends.
            if now() < ready(target) {
                event(.init(profile: target, next: target, switchAt: nil, mode: mode,
                            wakeAt: ready(target), preparationSeconds: preparation))
                publish()
                try await sleepUntil(ready(target))
                try Task.checkCancellation()
            }
            let state = states[target.id]!
            let visit = turns.map { turns in
                // Profiles that may run now (not resting, locked or off), this one included.
                let runnable = usable.filter { profile in
                    (records[profile.id]!.health.retryAt ?? .distantPast) <= now()
                        && (states[profile.id]!.restUntil.map { $0 <= now() } ?? true)
                }.count
                return ROMProfileRotation.visitSeconds(turns, runnable: max(1, runnable), switchSeconds: preparation)
            }
            let comments = turns?.comments.map { range -> Int in
                // A window's last few comments go with this visit rather than costing a switch for one or two.
                let drawn = Int.random(in: range)
                guard let cap = policy.maxComments, state.restUntil == nil, state.start != nil else { return drawn }
                let left = min(cap - state.counts.total, state.slots.count - state.nextSlot)
                return left > drawn && left - drawn < range.lowerBound ? left : drawn
            }
            event(.init(profile: target, next: next,
                        switchAt: now().addingTimeInterval(visit ?? TimeInterval(policy.activeSeconds)),
                        mode: mode, preparationSeconds: preparation))
            activeID = target.id
            publish()
            defer { activeID = nil }
            do {
                if let visit {
                    try await ThreadsRunContext.$turnEnd.withValue(now().addingTimeInterval(visit)) {
                        try await ThreadsRunContext.$turnComments.withValue(comments) {
                            try await runWindow(target, state)
                        }
                    }
                } else {
                    try await runWindow(target, state)
                }
                throw ROMProfileRotation.RotationError.workerStopped
            } catch is ThreadsLoop.TurnEnded where turns != nil {
                visited(target)
                try await close(target)
                lastFinished = target.id
            } catch let rest as ThreadsLoop.CycleRest {
                guard state.restUntil == rest.until, rest.until > now() else {
                    try await close(target)
                    throw ROMProfileRotation.RotationError.workerStopped
                }
                visited(target)
                try await close(target)
                lastFinished = target.id
            } catch {
                activeID = nil
                if error is CancellationError || Task.isCancelled || classify(error) != .profile {
                    try? await close(target)
                    throw error
                }
                // Its proxy stopped working mid-window. Slots it claimed stay claimed; the window resumes
                // after the lock if it is still open.
                try await lock(target, error)
                continue
            }
            activeID = nil
            publish()
        }
    }
}
