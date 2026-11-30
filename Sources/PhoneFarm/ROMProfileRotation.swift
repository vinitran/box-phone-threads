import Foundation

@MainActor
enum ROMProfileRotation {
    /// How long a profile keeps the phone in turn mode. A comment that started always finishes first.
    enum TurnLength: Equatable, Sendable {
        /// Drawn again for every visit within this range (`--rotate-profiles 15-20 …`).
        case fixed(ClosedRange<TimeInterval>)
        /// By how many profiles may run right now: fewer profiles, longer turns and fewer switches.
        case byProfiles

        /// Profiles that may run now (not resting, locked or off) → minutes per turn.
        nonisolated static let byProfileCount: [(profiles: ClosedRange<Int>, minutes: ClosedRange<Int>)] = [
            (1...2, 45...60), (3...4, 25...40), (5...Int.max, 15...25),
        ]

        func range(profiles: Int) -> ClosedRange<TimeInterval> {
            switch self {
            case .fixed(let range): return range
            case .byProfiles:
                let minutes = Self.byProfileCount.first { $0.profiles.contains(max(1, profiles)) }!.minutes
                return TimeInterval(minutes.lowerBound * 60)...TimeInterval(minutes.upperBound * 60)
            }
        }

        var label: String {
            switch self {
            case .fixed(let range):
                let low = Int(range.lowerBound / 60), high = Int(range.upperBound / 60)
                return low == high ? "\(low) phút" : "\(low)–\(high) phút"
            case .byProfiles: return "45–60 phút (1–2 profile), 25–40 phút (3–4), 15–25 phút (từ 5)"
            }
        }
    }

    /// A turn lasts at least this many times the measured switch, so switching costs at most about a
    /// seventh of the phone's time (within the turn range: a slow switch only lengthens turns up to its top).
    nonisolated static let turnsPerSwitchTime: TimeInterval = 6
    /// A switch is made only for a profile that can still use this many times the switch time in its
    /// window (time left before its deadline and its browsing cap); otherwise that window ends now.
    nonisolated static let worthwhilePerSwitchTime: TimeInterval = 4
    nonisolated static let minutesRange = 5...60
    nonisolated static let turnLabel = TurnLength.byProfiles.label

    /// The length of the visit starting now: a random length in the range for this many runnable profiles,
    /// never under `turnsPerSwitchTime` × the switch time (capped at the top of the range).
    static func visitSeconds(_ turns: TurnLength, runnable: Int, switchSeconds: TimeInterval,
                             random: (ClosedRange<TimeInterval>) -> TimeInterval = { .random(in: $0) }) -> TimeInterval {
        let range = turns.range(profiles: runnable)
        let floor = min(range.upperBound, turnsPerSwitchTime * switchSeconds)
        return max(range.lowerBound == range.upperBound ? range.lowerBound : random(range), floor)
    }

    enum Mode: String, CaseIterable, Identifiable {
        case restWindows, turns
        var id: Self { self }
        var title: String { self == .restWindows ? "Nhiều profile · theo ca nghỉ" : "Luân phiên nhiều profile" }
    }

    struct Status {
        let profile: ROMProfile
        let next: ROMProfile
        let switchAt: Date?
        var mode: Mode = .turns
        var wakeAt: Date? = nil
        var preparationSeconds: TimeInterval? = nil
    }

    enum RotationError: LocalizedError {
        case invalidSelection, workerStopped, couldNotStop
        var errorDescription: String? {
            switch self {
            case .invalidSelection: return "Chọn ít nhất hai profile khác nhau, mỗi profile có proxy ép tuyến riêng."
            case .workerStopped: return "Luồng Threads kết thúc trước hạn; đã dừng đổi profile để kiểm tra."
            case .couldNotStop: return "Chưa xác nhận đã dừng Threads và tiến trình điều khiển cũ; chưa chuyển profile."
            }
        }
    }

    /// `minimum` is 2 for choosing a rotation; turn mode also runs a single profile under the rotation caps.
    static func ordered(_ profiles: [ROMProfile], startingAt id: String?, minimum: Int = 2) throws -> [ROMProfile] {
        guard profiles.count >= max(1, minimum), Set(profiles.map(\.id)).count == profiles.count,
              Set(profiles.map(\.userID)).count == profiles.count,
              profiles.allSatisfy({ $0.canRotate }),
              Set(profiles.compactMap { $0.proxy?.address?.lowercased() }).count == profiles.count else {
            throw RotationError.invalidSelection
        }
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return profiles }
        return Array(profiles[index...]) + Array(profiles[..<index])
    }
}
