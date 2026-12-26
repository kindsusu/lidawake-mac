import Foundation

enum NoticeKind: String, CaseIterable {
    case battery, heat, cutoff, timer, jobs, estimate, unplug, restore
    var title: String {
        switch self {
        case .battery: return "배터리 잔량"
        case .heat: return "발열 상승"
        case .cutoff: return "보호 작동"
        case .timer: return "타이머 종료 전"
        case .jobs: return "작업 종료"
        case .estimate: return "배터리 시간 예측"
        case .unplug: return "충전기 분리"
        case .restore: return "설정 복구 실패"
        }
    }
    var urgent: Bool { self == .cutoff || self == .restore }
    var standardPriority: Int { urgent ? 5 : (self == .jobs || self == .estimate ? 3 : 4) }
    func key(_ suffix: String) -> String { "alerts.v2.\(rawValue).\(suffix)" }
}

struct NoticeDelivery: Equatable {
    let sound: Bool
    let priority: Int
}

/// Suppress repeated state changes, never a new timer deadline or another group of jobs.
struct NoticePolicy {
    private var last: [NoticeKind: Date] = [:]
    mutating func delivery(_ kind: NoticeKind, enabled: Bool, sound: Bool, priority: Int,
                           deduplicate: Bool, quiet: Bool, now: Date = Date()) -> NoticeDelivery? {
        guard enabled else { return nil }
        if deduplicate && !kind.urgent && kind != .timer && kind != .jobs,
           let at = last[kind], (0..<300).contains(now.timeIntervalSince(at)) { return nil }
        last[kind] = now
        let hour = Calendar.current.component(.hour, from: now)
        let muted = quiet && !kind.urgent && (hour >= 22 || hour < 7)
        let level = (1...5).contains(priority) ? priority : kind.standardPriority
        return NoticeDelivery(sound: sound && !muted, priority: muted ? 1 : level)
    }
}

struct ForecastWarning {
    private var warned = false
    mutating func shouldSend(_ minutes: Int?) -> Bool {
        guard let minutes else { warned = false; return false }
        if minutes > 40 { warned = false }
        guard !warned, (1...30).contains(minutes) else { return false }
        warned = true
        return true
    }
}

/// A notification never grants access to the Mac. The separate, private folder
/// is writable by the paired user's phone. Never execute file contents.
enum TimerReply: String, CaseIterable {
    case extend = "LidAwakeExtend", stop = "LidAwakeStop"
    func action(for id: UUID) -> [String:String] {
        ["action":"view","label": self == .extend ? "30분 연장" : "타이머 종료",
         "url":"shortcuts://run-shortcut?name=\(rawValue)&input=text&text=\(id.uuidString)"]
    }
    static func match(in folder: URL, id: UUID) -> Self? {
        guard folder.isFileURL, (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return nil }
        let hits = allCases.filter { action in
            let path = folder.appendingPathComponent(action.rawValue+".txt")
            let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var meta = stat()
            guard fstat(fd,&meta) == 0, (meta.st_mode & S_IFMT) == S_IFREG, (36...64).contains(meta.st_size) else { return false }
            var bytes = [UInt8](repeating: 0, count: 65)
            let n = read(fd, &bytes, 65)
            guard n == meta.st_size else { return false }
            let value = String(decoding: bytes.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return value == id.uuidString
        }
        return hits.count == 1 ? hits.first : nil
    }
}
