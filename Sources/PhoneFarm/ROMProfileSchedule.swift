import Foundation

/// What the rest-window runner remembers per profile UUID: its Threads schedule, whether it is
/// locked out after failures, and how many comments it sent today. Saved in SQLite (app_settings)
/// after every change so a crash, reboot or service restart resumes the same plan.
enum ROMProfileSchedule {
    /// A profile that failed is tried again after this long.
    nonisolated static let retrySeconds: TimeInterval = 60 * 60
    /// This many failures in a row turn the profile off until someone turns it back on.
    nonisolated static let failuresBeforeDisable = 3

    struct Health: Codable, Equatable {
        var failures = 0
        var retryAt: Date?
        var disabled = false
        var reason: String?
    }

    struct Record: Codable, Equatable {
        var state = ThreadsLoop.State.Snapshot()
        var health = Health()
        /// Local calendar day (yyyy-MM-dd) that `commentsToday` counts.
        var day: String?
        var commentsToday = 0
        /// When this profile last had the phone (turn mode picks the one that waited longest).
        var lastVisit: Date?
    }

    /// Where a failure belongs. A device failure stops every profile; a profile failure locks
    /// only that profile while the others keep their windows.
    enum FailureScope: Equatable { case device, profile }

    struct Entry: Equatable, Identifiable {
        enum Phase: Equatable {
            case preparing, active
            case ready
            case resting(until: Date)
            /// Turn mode: its next comment is due then.
            case waiting(until: Date)
            case retrying(at: Date)
            case disabled
        }
        let id: String
        let name: String
        let userID: Int
        let phase: Phase
        let cycle: Int
        let counts: ThreadsLoop.Counts
        let commentsToday: Int
        let health: Health
        /// Feed browsing used in the current window, and when that window ends (nil before it starts or while resting).
        var browsedSeconds = 0
        var windowEnds: Date? = nil

        var phaseLabel: String {
            switch phase {
            case .preparing: return "đang chuẩn bị"
            case .active: return "đang chạy"
            case .ready: return "sẵn sàng"
            case .resting(let until): return "nghỉ đến \(Self.time(until))"
            case .waiting(let until): return "chờ lượt lúc \(Self.time(until))"
            case .retrying(let at): return "tạm khóa, thử lại lúc \(Self.time(at))"
            case .disabled: return "đã tắt, chờ bật lại"
            }
        }

        static func time(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "HH:mm dd/MM"
            return formatter.string(from: date)
        }

        var json: [String: Any] {
            var object: [String: Any] = [
                "profileId": id, "name": name, "user": userID, "cycle": cycle,
                "promotions": counts.promotions, "ordinary": counts.ordinary,
                "commentsToday": commentsToday, "failures": health.failures, "status": phaseLabel,
                "browsedSeconds": browsedSeconds
            ]
            if let windowEnds { object["windowEnds"] = ISO8601DateFormatter().string(from: windowEnds) }
            switch phase {
            case .preparing: object["phase"] = "preparing"
            case .active: object["phase"] = "active"
            case .ready: object["phase"] = "ready"
            case .resting(let until): object["phase"] = "resting"; object["until"] = ISO8601DateFormatter().string(from: until)
            case .waiting(let until): object["phase"] = "waiting"; object["until"] = ISO8601DateFormatter().string(from: until)
            case .retrying(let at): object["phase"] = "locked"; object["until"] = ISO8601DateFormatter().string(from: at)
            case .disabled: object["phase"] = "disabled"
            }
            if let reason = health.reason { object["reason"] = reason }
            return object
        }
    }

    struct Store {
        let load: @MainActor (String) -> Record?
        let save: @MainActor (String, Record) -> Void

        /// Keeps nothing between runs (tests, and the five-minute test mode).
        static var memory: Store { Store(load: { _ in nil }, save: { _, _ in }) }

        static func key(serial: String, profileID: String) -> String { "rom.schedule.\(serial).\(profileID)" }

        static func sqlite(_ storage: PhoneFarmStore, serial: String) -> Store {
            Store(load: { id in
                guard let text = (try? storage.setting(key(serial: serial, profileID: id))) ?? nil else { return nil }
                return try? decoder.decode(Record.self, from: Data(text.utf8))
            }, save: { id, record in
                guard let data = try? encoder.encode(record) else { return }
                try? storage.saveSetting(key(serial: serial, profileID: id), value: String(decoding: data, as: UTF8.self))
            })
        }

        private static var encoder: JSONEncoder {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            return encoder
        }

        private static var decoder: JSONDecoder {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            return decoder
        }
    }

    static func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Adds comments the new snapshot recorded since the old one to today's count.
    static func counting(_ record: Record, newState: ThreadsLoop.State.Snapshot, at date: Date) -> Record {
        var record = record
        let today = dayKey(date)
        if record.day != today { record.day = today; record.commentsToday = 0 }
        // Only a rise in counts is a new comment. A new cycle is written one field at a time (cycle,
        // then start, then counts), so counts that only reset or carry over must not be added again.
        record.commentsToday += max(0, newState.counts.total - record.state.counts.total)
        record.state = newState
        return record
    }
}
