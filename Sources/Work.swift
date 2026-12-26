import Foundation
import Darwin

/// A PID can be reused while a timer is running. Keep the kernel start time (µs)
/// with it. An exec() can legitimately change the display name of the same job.
struct JobIdentity: Hashable, Codable, Sendable {
    let pid: Int32
    let name: String
    let birth: UInt64

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && lhs.birth == rhs.birth
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(pid)
        hasher.combine(birth)
    }
}

struct WorkSample {
    let job: JobIdentity
    let parent: Int32
    let cpuNanoseconds: UInt64
}

enum WorkMonitor {
    /// Only request the current user's process metadata. Avoid enumerating arguments,
    /// environment variables, file paths, terminal contents and window titles.
    private static func userPIDs() -> [Int32]? {
        let kind = UInt32(PROC_UID_ONLY)
        let size = MemoryLayout<Int32>.stride
        let bytes = proc_listpids(kind, getuid(), nil, 0)
        guard bytes > 0 else { return nil }
        var count = Int(bytes) / size + 64
        for _ in 0..<3 {
            var ids = [Int32](repeating: 0, count: count)
            let result = ids.withUnsafeMutableBytes {
                proc_listpids(kind, getuid(), $0.baseAddress, Int32($0.count))
            }
            guard result > 0 else { return nil }
            let found = Int(result) / size
            if found < count { return Array(ids.prefix(found)) }
            count *= 2
        }
        return nil
    }

    private static func kernelName<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func displayName(_ value: String) -> String {
        let last = (value as NSString).lastPathComponent
        let clean = String(last.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean == "/" ? "작업" : String(clean.prefix(64))
    }

    private static func birth(_ bsd: proc_bsdinfo) -> UInt64 {
        bsd.pbi_start_tvsec * 1_000_000 + bsd.pbi_start_tvusec
    }

    private static func running(_ bsd: proc_bsdinfo, pid: Int32) -> Bool {
        bsd.pbi_pid == UInt32(pid) && bsd.pbi_uid == getuid()
            && bsd.pbi_status != UInt32(SZOMB)
            && bsd.pbi_flags & UInt32(PROC_FLAG_INEXIT | PROC_FLAG_SYSTEM) == 0
    }

    static func isRunning(_ job: JobIdentity) -> Bool {
        guard job.pid > 1, job.pid != getpid(), job.birth > 0 else { return false }
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(job.pid, PROC_PIDTBSDINFO, 0, &bsd, size)
        if result == size { return running(bsd, pid: job.pid) && birth(bsd) == job.birth }
        // A transient read failure must not let the Mac sleep during an active job.
        if result <= 0 && errno == ESRCH { return false }
        return userPIDs()?.contains(job.pid) ?? true
    }

    static func snapshot() -> [WorkSample]? {
        guard let pids = userPIDs() else { return nil }
        let size = Int32(MemoryLayout<proc_taskallinfo>.size)
        let ownPID = getpid()
        var samples: [WorkSample] = []
        samples.reserveCapacity(pids.count)
        for pid in pids where pid > 1 && pid != ownPID {
            var info = proc_taskallinfo()
            guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size,
                  running(info.pbsd, pid: pid), info.pbsd.pbi_start_tvsec > 0 else { continue }
            let name = kernelName(info.pbsd.pbi_name)
            let executable = name.isEmpty ? kernelName(info.pbsd.pbi_comm) : name
            guard !executable.isEmpty else { continue }
            let job = JobIdentity(pid: pid, name: displayName(executable), birth: birth(info.pbsd))
            let cpu = info.ptinfo.pti_total_user + info.ptinfo.pti_total_system
            samples.append(WorkSample(job: job, parent: Int32(info.pbsd.pbi_ppid), cpuNanoseconds: cpu))
        }
        return samples.isEmpty ? nil : samples
    }

    static func names() -> Set<String> {
        Set((snapshot() ?? []).map { $0.job.name.lowercased() })
    }

    private static let tools: Set<String> = [
        "swift", "swiftc", "swift-frontend", "xcodebuild", "clang", "clang++", "make", "ninja", "cargo", "rustc",
        "node", "bun", "deno", "npm", "pnpm", "yarn", "java", "python", "python3", "ruby", "go", "ffmpeg",
        "codex", "claude", "gemini", "curl", "wget", "rsync", "docker", "colima", "pytest", "gradle", "git"
    ]
    private static let services: Set<String> = [
        "loginwindow", "dock", "finder", "systemuiserver", "cfprefsd", "distnoted", "launchservicesd",
        "notificationcenter", "controlcenter", "mds", "mdworker", "mdworker_shared", "lsd", "runningboardd",
        "coreservicesd", "trustd", "windowserver", "tccd", "sharedfilelistd", "nsurlsessiond", "appleeventsd"
    ]

    static func candidates() -> [JobIdentity] {
        let jobs = (snapshot() ?? []).map(\.job).filter {
            let name = $0.name.lowercased()
            return !services.contains(name) && !name.hasPrefix("com.apple.")
                && !name.contains(" helper") && !name.hasSuffix(".xpc") && !name.hasPrefix("webkit.")
        }
        return jobs.sorted {
            let l = tools.contains($0.name.lowercased()), r = tools.contains($1.name.lowercased())
            if l != r { return l }
            if $0.name == $1.name { return $0.pid < $1.pid }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

/// Keep one instance on the serial detection queue. A sleeping app or an open
/// conversation has no dedicated macOS “busy” flag. Estimate recent work from
/// CPU increments of the app, its helpers and its terminal children.
// All accesses (including reset) run on the same private serial queue.
final class SmartActivity: @unchecked Sendable {
    private static let assistants = [
        "claude": "claude", "claude-code": "claude", "claude code": "claude",
        "codex": "codex", "codex-aarch64-apple-darwin": "codex", "codex-x86_64-apple-darwin": "codex",
        "chatgpt": "codex", "gemini": "gemini", "gemini-cli": "gemini"
    ]
    private static let grace: TimeInterval = 180
    private var previous: [JobIdentity: UInt64] = [:]
    private var lastCheck: TimeInterval?
    private var pending = Set<String>()
    private var deadlines: [String: TimeInterval] = [:]

    func reset() {
        previous.removeAll()
        lastCheck = nil
        pending.removeAll()
        deadlines.removeAll()
    }

    func activeIDs() -> Set<String> {
        let samples = WorkMonitor.snapshot()
        let now = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
        return activeIDs(samples, at: now)
    }

    func activeIDs(_ samples: [WorkSample]?, at now: TimeInterval) -> Set<String> {
        deadlines = deadlines.filter { $0.value > now }
        guard let samples else { return Set(deadlines.keys) }
        let elapsed = now - (lastCheck ?? now)
        guard lastCheck == nil || elapsed >= 1 else { return Set(deadlines.keys) }
        var parents: [Int32: Int32] = [:]
        var owners: [Int32: String] = [:]
        var cpu: [JobIdentity: UInt64] = [:]
        for sample in samples {
            let job = sample.job
            parents[job.pid] = sample.parent
            if let id = Self.assistants[job.name.lowercased()] { owners[job.pid] = id }
            cpu[job] = sample.cpuNanoseconds
        }
        defer { previous = cpu; lastCheck = now }

        // Ignore old CPU totals after a gap, an initial launch or a PID change.
        guard elapsed > 0, elapsed <= Self.grace else {
            pending.removeAll()
            return Set(deadlines.keys)
        }
        var usage: [String: Double] = [:]
        for sample in samples {
            guard let before = previous[sample.job], sample.cpuNanoseconds > before else { continue }
            var pid = sample.job.pid
            // Bound the walk even for inconsistent samples taken during a fork/exit.
            for _ in 0..<32 {
                if let id = owners[pid] {
                    usage[id, default: 0] += Double(sample.cpuNanoseconds - before) / 1_000_000_000 / elapsed
                    break
                }
                guard let parent = parents[pid], parent > 1, parent != pid else { break }
                pid = parent
            }
        }
        // A burst of 8% of a core or two consecutive samples at 3% avoids idle UI jitter.
        var next = Set<String>()
        for (id, fraction) in usage where fraction >= 0.03 {
            if fraction >= 0.08 || pending.contains(id) { deadlines[id] = now + Self.grace }
            next.insert(id)
        }
        pending = next
        return Set(deadlines.keys)
    }
}
