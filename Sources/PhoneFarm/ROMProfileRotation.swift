import Foundation

@MainActor
enum ROMProfileRotation {
    /// Turn mode: about how long each profile keeps the phone; the CLI can set another
    /// (`--rotate-profiles MINUTES …`). A comment that started always finishes first.
    nonisolated static let secondsPerProfile: TimeInterval = 15 * 60
    nonisolated static let minutesRange = 5...60

    enum Mode: String, CaseIterable, Identifiable {
        case restWindows, turns
        var id: Self { self }
        var title: String { self == .restWindows ? "Nhiều profile · theo ca nghỉ" : "Xoay theo lượt · ~\(Int(ROMProfileRotation.secondsPerProfile / 60)) phút" }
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

    static func ordered(_ profiles: [ROMProfile], startingAt id: String?) throws -> [ROMProfile] {
        guard profiles.count >= 2, Set(profiles.map(\.id)).count == profiles.count,
              Set(profiles.map(\.userID)).count == profiles.count,
              profiles.allSatisfy({ $0.canRotate }),
              Set(profiles.compactMap { $0.proxy?.address?.lowercased() }).count == profiles.count else {
            throw RotationError.invalidSelection
        }
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return profiles }
        return Array(profiles[index...]) + Array(profiles[..<index])
    }
}
