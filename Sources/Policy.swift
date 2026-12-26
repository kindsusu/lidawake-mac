import Foundation

/// A pending restore belongs to this app only if it changed an observed false to true.
/// Neither an unknown value nor a pre-existing system override is permission to clear it.
final class LidLease {
    private let read: () -> Bool?
    private let write: (Bool) -> Bool
    private let remember: (Bool) -> Void
    private(set) var owned: Bool
    private(set) var actual: Bool?
    private(set) var restoring = false
    private(set) var attempts = 0

    init(owned: Bool, read: @escaping () -> Bool?, write: @escaping (Bool) -> Bool,
         remember: @escaping (Bool) -> Void) {
        self.owned = owned
        self.read = read
        self.write = write
        self.remember = remember
    }

    private func mark(_ value: Bool) {
        if owned != value { owned = value; remember(value) }
    }

    func refresh() { actual = read() }

    @discardableResult
    func reconcile(want: Bool, force: Bool = false) -> Bool {
        refresh()
        if want {
            restoring = false
            if actual == true { attempts = 0; return true }
            guard actual == false, force || attempts < 3 else { return false }
            // Keep crash recovery local to changes we initiated.
            mark(true)
            attempts += 1
            let ok = write(true)
            refresh()
            if !ok || actual == false { mark(false) }
            if actual == true { attempts = 0 }
            return actual == true
        }
        guard owned else { restoring = false; attempts = 0; return true }
        if !restoring { attempts = 0 }
        if actual == true && (force || attempts < 3) {
            attempts += 1
            _ = write(false)
            refresh()
        }
        if actual == false {
            mark(false)
            restoring = false
            attempts = 0
            return true
        }
        restoring = true
        return false
    }
}

enum SessionPolicy {
    static func cutoff(low: Bool, hot: Bool, guardBattery: Bool, guardHeat: Bool) -> String? {
        if guardHeat && hot { return "발열" }
        if guardBattery && low { return "배터리 20% 미만" }
        return nil
    }

    static func sleepAllowed(original: UInt64, current: UInt64, active: Bool, lidClosed: Bool,
                             external: Bool, disabled: Bool?, cutoffStillApplies: Bool) -> Bool {
        original == current && !active && lidClosed && !external &&
            disabled == false && cutoffStillApplies
    }

    static func extended(_ deadline: Date?, minutes: Int, now: Date = Date()) -> Date? {
        guard let deadline, deadline > now, [15,30].contains(minutes) else { return nil }
        return deadline.addingTimeInterval(Double(minutes) * 60)
    }
}

struct AwakeProfile: Codable, Equatable {
    var lid: Bool
    var onlyAC: Bool
    var display: Bool
    var auto: Bool
    var smart: Bool
    static let names = ["개발","다운로드","회의","외출"]
    static let defaults: [String: AwakeProfile] = [
        "개발": .init(lid: true, onlyAC: false, display: false, auto: true, smart: false),
        "다운로드": .init(lid: true, onlyAC: true, display: false, auto: true, smart: false),
        "회의": .init(lid: false, onlyAC: false, display: true, auto: false, smart: false),
        "외출": .init(lid: true, onlyAC: true, display: false, auto: false, smart: false)
    ]
    var summary: String {
        let lidText = !lid ? "덮개 열림만" : onlyAC ? "충전기 연결 시 덮개 유지" : "덮개 유지"
        return [lidText, display ? "화면 유지" : "화면 자동 꺼짐 허용",
                auto ? (smart ? "AI 활동 감지" : "자동 켜기") : "자동 켜기 안 함"].joined(separator: " · ")
    }
}
