import Foundation
@main enum NoticeTests {
    static func main() throws {
        var p = NoticePolicy()
        let date = Calendar.current.date(bySettingHour: 23, minute: 0, second: 0, of: Date())!
        func check(_ kind: NoticeKind, _ seconds: Double = 0, on: Bool = true) -> NoticeDelivery? {
            p.delivery(kind, enabled: on, sound: true, priority: 0, deduplicate: true, quiet: true, now: date.addingTimeInterval(seconds))
        }
        precondition(check(.battery, on:false) == nil)
        precondition(check(.battery) == NoticeDelivery(sound:false,priority:1))
        precondition(check(.battery,299) == nil && check(.battery,300) != nil)
        precondition(check(.cutoff) == NoticeDelivery(sound:true,priority:5))
        precondition(check(.restore)?.sound == true && check(.restore) != nil)
        precondition(check(.timer) != nil && check(.timer) != nil)
        var w = ForecastWarning()
        precondition(!w.shouldSend(nil) && !w.shouldSend(31) && w.shouldSend(30))
        precondition(!w.shouldSend(25) && !w.shouldSend(39) && !w.shouldSend(28))
        precondition(!w.shouldSend(45) && w.shouldSend(20))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LidAwake-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID(), add = dir.appendingPathComponent("LidAwakeExtend.txt")
        let stop = dir.appendingPathComponent("LidAwakeStop.txt")
        try (id.uuidString+"\n").write(to:add,atomically:true,encoding:.utf8)
        precondition(TimerReply.match(in:dir,id:id) == .extend)
        precondition(TimerReply.match(in:dir,id:UUID()) == nil)
        try id.uuidString.write(to:stop,atomically:true,encoding:.utf8)
        precondition(TimerReply.match(in:dir,id:id) == nil)
        try FileManager.default.removeItem(at:add)
        try FileManager.default.createSymbolicLink(at:add,withDestinationURL:stop)
        precondition(TimerReply.match(in:dir,id:id) == .stop)
        precondition(TimerReply.extend.action(for:id)["url"]?.hasSuffix(id.uuidString) == true)
        print("PASS: quiet hours, urgency, dedup, 30-minute estimate, timer replies and stale/ambiguous files")
    }
}
