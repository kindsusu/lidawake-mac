import Foundation
import Carbon.HIToolbox

/// 15초 주기와 세션·전원 변경 시 호출한다. 앱이 멈춰 있던 구간은 합산하지 않는다.
final class UsageLog {
    private struct Summary: Codable {
        var day: Date
        var elapsed: TimeInterval = 0
        var drain = 0
        var entries: [String] = []
    }

    private struct Sample {
        let date: Date
        let active: Bool
        let level: Int?
        let onAC: Bool
    }

    private static let key = "lidawake.usage.v1"
    private static let target = 20
    private static let maxGap: TimeInterval = 120
    private let defaults: UserDefaults
    private var summary: Summary
    private var previous: Sample?
    private var trend: [(date: Date, level: Int)] = []
    private var lastSave: Date?
    private(set) var minutesToLimit: Int?
    private(set) var estimate = "배터리 사용 시 측정"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        summary = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Summary.self, from: $0) }
            ?? Summary(day: Calendar.current.startOfDay(for: Date()))
    }

    var history: [String] { summary.entries }

    var today: String {
        let minutes = Int(summary.elapsed / 60)
        let time = minutes == 0 && summary.elapsed > 0 ? "1분 미만" : Self.duration(minutes)
        return "유지 \(time) · 배터리 \(summary.drain)%p 소모"
    }

    private static func duration(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes)분" }
        return "\(minutes / 60)시간" + (minutes % 60 == 0 ? "" : " \(minutes % 60)분")
    }

    /// 호출자는 고정된 동작 이름과 종료 사유만 전달한다. 작업 이름·인수·경로는 보관하지 않는다.
    func record(_ message: String, now: Date = Date()) {
        let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 100,
              !clean.contains(where: { $0.isNewline || $0 == "/" || $0 == "\\" }) else { return }
        let t = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: now)
        let stamp = String(format: "%02d.%02d %02d:%02d", t.month ?? 0, t.day ?? 0, t.hour ?? 0, t.minute ?? 0)
        summary.entries.insert("\(stamp)  \(clean)", at: 0)
        if summary.entries.count > 50 { summary.entries.removeLast(summary.entries.count - 50) }
        save(now)
    }

    func clear() {
        summary = Summary(day: Calendar.current.startOfDay(for: Date()))
        previous = nil
        trend.removeAll()
        lastSave = nil
        minutesToLimit = nil
        defaults.removeObject(forKey: Self.key)
        estimate = "배터리 사용 시 측정"
    }

    func sample(active: Bool, percent: Int?, onAC: Bool, now: Date = Date()) {
        let start = Calendar.current.startOfDay(for: now)
        let changedDay = start != summary.day
        if changedDay {
            summary.day = start
            summary.elapsed = 0
            summary.drain = 0
        }
        let level = percent.flatMap { (0...100).contains($0) ? $0 : nil }
        let current = Sample(date: now, active: active, level: level, onAC: onAC)
        let gap = previous.map { now.timeIntervalSince($0.date) } ?? 0
        let contiguous = gap >= 0 && gap <= Self.maxGap
        let startFresh = !contiguous || previous?.onAC != onAC || previous?.active != active
        if let old = previous, old.active, contiguous {
            // 끝내는 순간까지의 시간은 이전 상태에 귀속한다. 자정 전 배터리 변화량은 추측하지 않는다.
            summary.elapsed += now.timeIntervalSince(max(old.date, start))
            if !changedDay && !old.onAC && !onAC, let from = old.level, let to = level, from > to {
                summary.drain += from - to
            }
        }
        previous = current
        if startFresh { trend.removeAll(keepingCapacity: true) }
        estimate = forecast(current)
        if startFresh || changedDay || (active && now.timeIntervalSince(lastSave ?? .distantPast) >= 60) {
            save(now)
        }
    }

    private func forecast(_ sample: Sample) -> String {
        minutesToLimit = nil
        guard let level = sample.level, !sample.onAC, sample.active else {
            trend.removeAll(keepingCapacity: true)
            if sample.level == nil { return "배터리 정보 없음" }
            return sample.onAC ? "충전기 연결 중" : "켜면 예상 시간 측정"
        }
        let target = Self.target
        if level <= target {
            minutesToLimit = 0
            return "배터리 \(target)% 이하"
        }
        // 최근 한 시간만 반영한다. 잔량이 늘면 전원 전환 또는 배터리 보정으로 보고 새로 측정한다.
        if let last = trend.last, level > last.level { trend.removeAll(keepingCapacity: true) }
        let cutoff = sample.date.addingTimeInterval(-3600)
        trend.removeAll { $0.date < cutoff }
        if trend.isEmpty || sample.date.timeIntervalSince(trend.last!.date) >= 30 {
            trend.append((sample.date, level))
        }
        guard let first = trend.first, sample.date.timeIntervalSince(first.date) >= 300,
              first.level - level >= 2 else { return "\(target)%까지 측정 중" }
        let seconds = sample.date.timeIntervalSince(first.date) * Double(level - target) / Double(first.level - level)
        let remaining = max(1, Int((seconds / 60).rounded()))
        minutesToLimit = remaining
        return "\(target)%까지 약 \(Self.duration(remaining))"
    }

    private func save(_ now: Date) {
        guard let data = try? JSONEncoder().encode(summary) else { return }
        defaults.set(data, forKey: Self.key)
        lastSave = now
    }
}

/// 앱 이벤트 루프에서만 사용한다. 두 등록 중 하나라도 충돌하면 모두 해제한다.
final class GlobalShortcuts {
    private static let signature: OSType = 0x4C644177 // LdAw
    private var installed: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var handler: ((String) -> Void)?
    private var pressed = Set<UInt32>()

    static func action(for id: EventHotKeyID) -> String? {
        guard id.signature == signature else { return nil }
        switch id.id {
        case 1: return "power"
        case 2: return "extend:30"
        default: return nil
        }
    }

    @discardableResult
    func start(_ handler: @escaping (String) -> Void) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        if eventHandler != nil { self.handler = handler; return true }
        let target = GetApplicationEventTarget()
        var events = [UInt32(kEventHotKeyPressed), UInt32(kEventHotKeyReleased)].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: $0)
        }
        let result = InstallEventHandler(target, { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  let action = GlobalShortcuts.action(for: id) else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<GlobalShortcuts>.fromOpaque(context).takeUnretainedValue()
            if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                owner.pressed.remove(id.id)
            } else if owner.pressed.insert(id.id).inserted {
                owner.handler?(action)
            }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        guard result == noErr else { stop(); return false }

        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        for (index, code) in [kVK_ANSI_K, kVK_ANSI_E].enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: UInt32(index + 1))
            guard RegisterEventHotKey(UInt32(code), modifiers, id, target, UInt32(kEventHotKeyExclusive), &ref) == noErr,
                  let ref else {
                stop()
                return false
            }
            installed.append(ref)
        }
        self.handler = handler
        return true
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        handler = nil
        for key in installed { UnregisterEventHotKey(key) }
        installed.removeAll()
        pressed.removeAll()
        if let ref = eventHandler { RemoveEventHandler(ref); eventHandler = nil }
    }

    deinit { stop() }
}
