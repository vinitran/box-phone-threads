import Foundation

/// Two or more profiles share one phone. Every profile keeps its own Threads schedule (five promotions,
/// each followed by one or two ordinary replies, in a three-hour window, then four hours of rest).
///
/// - Rest windows (`turnSeconds == nil`): a profile keeps the phone for its whole window; the phone goes
///   to the profile that has waited longest.
/// - Turns (`turnSeconds` set): a profile keeps the phone for about that long, for one comment (two if
///   the next is due in time), then the phone goes to the profile whose next comment is due first. A turn
///   ends only between comments, never while typing or sending.
@MainActor
enum ROMProfileAlternation {
    struct SelectionError: LocalizedError {
        var errorDescription: String? { "Chế độ theo ca nghỉ cần ít nhất hai profile, mỗi profile có proxy riêng." }
    }

    struct AllDisabled: LocalizedError, ThreadsLoopStop {
        let reasons: [String]
        var errorDescription: String? {
            "Mọi profile đã chọn đều bị tắt sau \(ROMProfileSchedule.failuresBeforeDisable) lần lỗi liên tiếp. "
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
        turnSeconds: TimeInterval? = nil,
        now: @escaping @MainActor () -> Date = { Date() },
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleepUntil: @escaping @MainActor (Date) async throws -> Void = { until in
            while Date() < until {
                try await Task.sleep(for: .seconds(min(60, max(0, until.timeIntervalSinceNow))))
            }
            try Task.checkCancellation()
        }
    ) async throws {
        guard profiles.count >= 2 else { throw SelectionError() }
        let targets = try ROMProfileRotation.ordered(profiles, startingAt: id)
        var records: [String: ROMProfileSchedule.Record] = [:]
        var states: [String: ThreadsLoop.State] = [:]
        var activeID: String?
        var preparingID: String?
        let mode: ROMProfileRotation.Mode = turnSeconds == nil ? .restWindows : .turns

        /// When this profile's next comment is due (turn mode). A new window starts on arrival.
        func nextDue(_ state: ThreadsLoop.State) -> Date {
            if let rest = state.restUntil { return rest }
            guard let start = state.start, state.nextSlot < state.slots.count else { return .distantPast }
            return max(start.addingTimeInterval(TimeInterval(state.slots[state.nextSlot].offset)), state.earliestNext)
        }
        /// Turn mode: a window with nothing left to send before its deadline rests from that deadline now,
        /// instead of costing a profile switch just to find that out.
        func closeFinishedWindows() {
            guard turnSeconds != nil else { return }
            for state in states.values where state.restUntil == nil && state.graceEnd == nil {
                guard let start = state.start else { continue }
                let deadline = start.addingTimeInterval(TimeInterval(ThreadsLoop.activeSeconds))
                let next = state.nextSlot < state.slots.count ? nextDue(state) : deadline
                if next >= deadline || now() >= deadline {
                    state.restUntil = deadline.addingTimeInterval(TimeInterval(ThreadsLoop.cycleRestSeconds))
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
                else if turnSeconds != nil, nextDue(state) > now() { phase = .waiting(until: nextDue(state)) }
                else { phase = .ready }
                return .init(id: profile.id, name: profile.name, userID: profile.userID, phase: phase, cycle: state.cycle,
                             counts: state.counts, commentsToday: record.day == today ? record.commentsToday : 0, health: health)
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
            let due = turnSeconds == nil ? state.restUntil ?? .distantPast : nextDue(state)
            return max(due, health.retryAt ?? .distantPast)
        }
        /// A window cut off by a restart: it resumes first, before its deadline passes unused. Turns pick
        /// by the next due comment instead, which already serves an overdue window first.
        func hasOpenWindow(_ profile: ROMProfile) -> Bool {
            guard turnSeconds == nil else { return false }
            let state = states[profile.id]!
            guard let start = state.start, state.restUntil == nil else { return false }
            return start.addingTimeInterval(TimeInterval(ThreadsLoop.activeSeconds)) > now()
        }
        func close(_ profile: ROMProfile) async throws {
            let closed = await Task.detached { @MainActor in await stopSession(profile) }.value
            guard closed else { throw ROMProfileRotation.RotationError.couldNotStop }
        }
        /// A failure that belongs to one profile (its proxy, its apps): close its Threads, lock it for an
        /// hour (off after three in a row) and let another profile take the phone. Two different profiles
        /// failing back to back points at the phone or its network, so that stops everything.
        func lock(_ target: ROMProfile, _ error: Error) async throws {
            currentID = nil
            var health = records[target.id]!.health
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
            let target = eligible.first(where: hasOpenWindow)
                ?? eligible.filter { $0.id != lastFinished }.min(by: { ready($0) < ready($1) })
                ?? eligible.first ?? usable.min(by: { ready($0) < ready($1) })!
            let next = usable.filter { $0.id != target.id }.min(by: { ready($0) < ready($1) }) ?? target
            let changesUser = currentID != target.id
            let prepareAt = ready(target).addingTimeInterval(-(changesUser ? preparation : 0))
            if now() < prepareAt {
                let current = targets.first { $0.id == currentID } ?? target
                event(.init(profile: current, next: target, switchAt: nil, mode: mode,
                            wakeAt: prepareAt, preparationSeconds: preparation))
                publish()
                try await sleepUntil(prepareAt)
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
            event(.init(profile: target, next: next,
                        switchAt: now().addingTimeInterval(turnSeconds ?? TimeInterval(ThreadsLoop.activeSeconds)),
                        mode: mode, preparationSeconds: preparation))
            activeID = target.id
            publish()
            defer { activeID = nil }
            do {
                if let turnSeconds {
                    try await ThreadsRunContext.$turnEnd.withValue(now().addingTimeInterval(turnSeconds)) {
                        try await runWindow(target, state)
                    }
                } else {
                    try await runWindow(target, state)
                }
                throw ROMProfileRotation.RotationError.workerStopped
            } catch is ThreadsLoop.TurnEnded where turnSeconds != nil {
                try await close(target)
                lastFinished = target.id
            } catch let rest as ThreadsLoop.CycleRest {
                guard state.restUntil == rest.until, rest.until > now() else {
                    try await close(target)
                    throw ROMProfileRotation.RotationError.workerStopped
                }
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
