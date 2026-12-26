import Foundation
@main enum PolicyTests {
    static func main() {
        var system: Bool? = true
        var changes = [Bool](), own = false, allow = true
        func lease() -> LidLease {
            LidLease(owned: own, read: {system}, write: { v in
                changes.append(v)
                if allow { system = v }
                return allow
            }, remember: {own = $0})
        }
        let a = lease()
        precondition(a.reconcile(want: false) && a.reconcile(want: true))
        precondition(a.reconcile(want: false) && changes.isEmpty && !own && system == true)
        system = nil
        precondition(!a.reconcile(want: true) && changes.isEmpty)
        system = false
        precondition(a.reconcile(want: true) && own && changes == [true])
        allow = false
        for _ in 0..<7 { precondition(!a.reconcile(want: false)) }
        precondition(a.restoring && changes.count == 4 && own && system == true)
        allow = true
        precondition(a.reconcile(want: false, force: true) && !own && !a.restoring && system == false)
        precondition(a.reconcile(want: true) && own)
        let recovered = lease()
        precondition(recovered.reconcile(want: false) && !own && system == false)
        var overridden = false
        let other = LidLease(owned: false, read: { overridden }, write: { requested in
            precondition(requested, "never clear a foreign override")
            overridden = true
            return false
        }, remember: { _ in })
        _ = other.reconcile(want: true)
        precondition(!other.owned && other.reconcile(want: false) && overridden)
        let now = Date(), end = now.addingTimeInterval(350)
        precondition(SessionPolicy.extended(end, minutes: 30, now: now) == end.addingTimeInterval(1800))
        precondition(SessionPolicy.extended(now, minutes: 30, now: now) == nil)
        for low in [false,true] { for hot in [false,true] {
            for g in [false,true] { for h in [false,true] {
                let reason = SessionPolicy.cutoff(low: low, hot: hot, guardBattery: g, guardHeat: h)
                precondition((reason != nil) == ((low && g) || (hot && h)))
            }}
        }}
        for mask in 0..<64 {
            let ok = SessionPolicy.sleepAllowed(original: 1, current: mask&1 == 0 ? 1 : 2,
                active: mask&2 != 0, lidClosed: mask&4 == 0, external: mask&8 != 0,
                disabled: mask&16 != 0, cutoffStillApplies: mask&32 == 0)
            precondition(ok == (mask == 0))
        }
        precondition(!SessionPolicy.sleepAllowed(original: 1,current: 1,active: false,lidClosed: true,
                external: false,disabled: nil,cutoffStillApplies: true))
        let encoded = try! JSONEncoder().encode(AwakeProfile.defaults)
        precondition(try! JSONDecoder().decode([String:AwakeProfile].self,from: encoded)==AwakeProfile.defaults)
        print("PASS: restore ownership, failed restore, recovery, timeout, 16 guard combinations, 65 delayed sleep combinations, profiles")
    }
}
