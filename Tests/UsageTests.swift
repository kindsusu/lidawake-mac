import Foundation
import Carbon.HIToolbox

/// 이중 객체가 데이터를 메모리에만 보관한다. 앱 도메인과 실제 단축키를 건드리지 않는다.
private final class MemoryDefaults: UserDefaults {
    var storage: [String: Data] = [:]
    override func set(_ value: Any?, forKey key: String) {
        storage[key] = value as? Data
    }
    override func data(forKey key: String) -> Data? { storage[key] }
    override func removeObject(forKey key: String) { storage.removeValue(forKey: key) }
}

@main
enum UsageTests {
    static func main() {
        let db = MemoryDefaults()
        let log = UsageLog(defaults: db)
        let day = Calendar.current.startOfDay(for: Date())
        let noon = day.addingTimeInterval(43_200)

        func take(_ seconds: Int, _ percent: Int?, ac: Bool = false, active: Bool = true) {
            log.sample(active: active, percent: percent, onAC: ac, now: noon.addingTimeInterval(Double(seconds)))
        }

        take(0, 80, ac: true)
        precondition(log.minutesToLimit == nil)
        take(60, 85, ac: true)
        precondition(log.estimate.contains("충전기"))
        take(120, 85)
        take(180, 84)
        take(240, 84)
        take(300, 84)
        take(360, 83)
        precondition(log.estimate.contains("측정 중"))
        take(420, 82)
        precondition(log.minutesToLimit == 103)
        precondition(log.estimate == "20%까지 약 1시간 43분")
        precondition(log.today == "유지 7분 · 배터리 3%p 소모")
        take(480, 81, active: false)
        precondition(log.minutesToLimit == nil)
        take(540, 70, active: false)
        precondition(log.today == "유지 8분 · 배터리 4%p 소모")
        precondition(log.estimate.contains("켜면"))
        take(600, 70)
        precondition(log.estimate.contains("측정 중"))
        take(660, 99, ac: true)
        take(720, 75)
        precondition(log.today == "유지 10분 · 배터리 4%p 소모")
        take(780, nil)
        precondition(log.estimate.contains("정보 없음"))
        take(840, 20)
        precondition(log.minutesToLimit == 0)
        precondition(log.estimate.contains("이하"))
        take(900, 111)
        precondition(log.minutesToLimit == nil)
        precondition(log.estimate.contains("정보 없음"))
        take(960, 40)
        take(4000, 35)
        precondition(log.minutesToLimit == nil)
        precondition(log.today == "유지 14분 · 배터리 4%p 소모")
        take(3900, 34)
        precondition(log.today == "유지 14분 · 배터리 4%p 소모")
        precondition(log.estimate.contains("측정 중"))

        log.record("타이머 종료", now: noon)
        log.record("/sensitive/path", now: noon)
        log.record("예시\n명령", now: noon)
        precondition(log.history.count == 1 && log.history[0].contains("12:00"))
        let relaunched = UsageLog(defaults: db)
        precondition(relaunched.history == log.history && relaunched.today == log.today)
        relaunched.sample(active: true, percent: 30, onAC: false, now: noon.addingTimeInterval(4000))
        precondition(relaunched.today == log.today)
        precondition(relaunched.estimate.contains("측정 중"))

        let midnight = Calendar.current.date(byAdding: .day, value: 1, to: day)!
        relaunched.sample(active: true, percent: 30, onAC: false, now: midnight.addingTimeInterval(-45))
        relaunched.sample(active: true, percent: 29, onAC: false, now: midnight.addingTimeInterval(15))
        precondition(relaunched.today == "유지 1분 미만 · 배터리 0%p 소모")
        relaunched.sample(active: false, percent: 28, onAC: false, now: midnight.addingTimeInterval(60))
        precondition(relaunched.today == "유지 1분 · 배터리 1%p 소모")
        for i in 1...55 { relaunched.record("테스트 \(i)", now: midnight) }
        precondition(relaunched.history.count == 50)
        precondition(relaunched.history.first?.hasSuffix("테스트 55") == true)
        precondition(relaunched.history.last?.hasSuffix("테스트 6") == true)
        relaunched.clear()
        precondition(db.storage.isEmpty && relaunched.history.isEmpty && relaunched.today.contains("유지 0분"))

        let limit = UsageLog(defaults: db)
        for minute in 0...5 {
            limit.sample(active: true, percent: 34 - min(minute, 2), onAC: false,
                         now: noon.addingTimeInterval(Double(minute * 60)))
        }
        precondition(limit.minutesToLimit == 30 && limit.estimate == "20%까지 약 30분")
        limit.sample(active: true, percent: 31, onAC: false, now: noon.addingTimeInterval(360))
        precondition(limit.minutesToLimit == 22)
        limit.sample(active: true, percent: 31, onAC: true, now: noon.addingTimeInterval(361))
        precondition(limit.minutesToLimit == nil)
        limit.sample(active: true, percent: 19, onAC: false, now: noon.addingTimeInterval(362))
        precondition(limit.minutesToLimit == 0)
        limit.clear()
        precondition(limit.minutesToLimit == nil)

        let registered: OSType = 0x4C644177
        func action(_ code: UInt32, signature: OSType = registered) -> String? {
            GlobalShortcuts.action(for: EventHotKeyID(signature: signature, id: code))
        }
        precondition(action(1) == "power" && action(2) == "extend:30")
        precondition(action(3) == nil && action(1, signature: 0) == nil)
        print("UsageTests passed — daily time/drain, forecast, adapter transitions, restart, clock changes, history and shortcut mapping")
    }
}
