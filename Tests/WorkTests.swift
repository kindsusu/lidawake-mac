import Foundation
import Darwin

@main
enum WorkTests {
    static func sample(_ pid: Int32, _ name: String, _ milliseconds: UInt64,
                       parent: Int32 = 1, birth: UInt64 = 1) -> WorkSample {
        WorkSample(job: JobIdentity(pid: pid, name: name, birth: birth),
                   parent: parent, cpuNanoseconds: milliseconds * 1_000_000)
    }

    static func checkIdentity() throws {
        let job = JobIdentity(pid: 99, name: "swift", birth: 123456)
        precondition(WorkMonitor.displayName("/tmp/\u{202E}swift\n") == job.name)
        precondition(job != JobIdentity(pid: 99, name: "swift", birth: 123457))
        precondition(job == JobIdentity(pid: 99, name: "clang", birth: job.birth))
        let encoded = try JSONEncoder().encode(job)
        let decoded = try JSONDecoder().decode(JobIdentity.self, from: encoded)
        precondition(decoded == job && decoded.name == job.name)
        precondition(!WorkMonitor.isRunning(JobIdentity(pid: -1, name: "", birth: 1)))
    }

    static func checkActivity() {
        let activity = SmartActivity()
        let idle = sample(2, "Codex", 10_000)
        precondition(activity.activeIDs([idle], at: 0).isEmpty)
        precondition(activity.activeIDs([idle, sample(3, "other", 2000)], at: 15).isEmpty)
        // A reused PID's lifetime usage must never appear as a fresh spike.
        let replacement = sample(2, "Codex", 200_000, birth: 2)
        precondition(activity.activeIDs([replacement], at: 30).isEmpty)
        let helper = sample(4, "Helper", 300, parent: 2)
        precondition(activity.activeIDs([replacement, helper, sample(5, "swift", 510, parent: 4)], at: 45).isEmpty)
        let busy = [replacement, helper, sample(5, "swift", 2010, parent: 4)]
        precondition(activity.activeIDs(busy, at: 60) == ["codex"])
        precondition(activity.activeIDs(busy, at: 165) == ["codex"])
        precondition(activity.activeIDs(nil, at: 225) == ["codex"])
        precondition(activity.activeIDs(busy, at: 240).isEmpty)

        activity.reset()
        let start = [sample(2, "Claude", 0), sample(8, "Gemini", 0), sample(7, "Codexception", 0)]
        precondition(activity.activeIDs(start, at: 0).isEmpty)
        let pulse = [sample(2, "Claude", 500), sample(8, "Gemini", 500), sample(7, "Codexception", 3000)]
        precondition(activity.activeIDs(pulse, at: 15).isEmpty)
        let both = [sample(2, "Claude", 1000), sample(8, "Gemini", 1000), sample(7, "Codexception", 6000)]
        precondition(activity.activeIDs(both, at: 30) == ["claude", "gemini"])
        activity.reset()
        precondition(activity.activeIDs(both, at: 45).isEmpty)
        precondition(activity.activeIDs([sample(2, "Claude", 100_000)], at: 500).isEmpty)
        precondition(activity.activeIDs([sample(2, "Claude", 100_005)], at: 515).isEmpty)
    }

    static func checkChild() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["2"]
        try child.run()
        defer { child.waitUntilExit() }
        let start = DispatchTime.now().uptimeNanoseconds
        let jobs = WorkMonitor.candidates()
        guard let job = jobs.first(where: { $0.pid == child.processIdentifier }) else {
            fatalError("Test process missing from the task picker")
        }
        precondition(job.birth > 0 && job.name == "sleep")
        precondition(!jobs.contains { $0.pid == getpid() })
        precondition(WorkMonitor.isRunning(job))
        precondition(!WorkMonitor.isRunning(JobIdentity(pid: job.pid, name: job.name, birth: job.birth - 1)))
        precondition(WorkMonitor.names().contains("sleep"))
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        print("Picker and identity checks plus process-name collection finished in \(elapsed) ms")
        child.waitUntilExit()
        precondition(!WorkMonitor.isRunning(job))
    }

    static func main() throws {
        try checkIdentity()
        checkActivity()
        try checkChild()
        print("WorkMonitor and SmartActivity tests passed")
    }
}
