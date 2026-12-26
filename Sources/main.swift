// 깨어있기 (LidAwake) — 메뉴 막대에서 켜고 끄는 잠자기 방지 앱
// - 일반 잠자기 방지: IOPMAssertion (관리자 권한 불필요)
// - 덮개 닫아도 계속 실행: pmset disablesleep (처음 한 번 등록한 sudoers 규칙으로 실행)
// - 시간 제한, 배터리 부족·발열 자동 해제, 해제 시 덮개가 닫혀 있으면 바로 잠자기
// - 충전 중에만 덮개 유지(선택), 앱·다운로드 감지 시 자동 켜기, 남은 시간 표시
// - 위치: 메뉴 막대 오른쪽 또는 노치 왼쪽

import Cocoa
import SwiftUI
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement
import UniformTypeIdentifiers

let sudoersPath = "/etc/sudoers.d/lidawake"
let pmsetPath = "/usr/bin/pmset"
let batteryLimit = 20
let powerChanged = Notification.Name("LidAwakePowerSourceChanged")

// MARK: - 시스템 명령

@discardableResult
func runCommand(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

func runOutput(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

enum Power {
    /// 이 앱용 sudoers 규칙이 등록되어 비밀번호 없이 pmset을 쓸 수 있는가
    static func hasPermission() -> Bool {
        guard FileManager.default.fileExists(atPath: sudoersPath) else { return false }
        return runCommand("/usr/bin/sudo", ["-n", "-l", pmsetPath, "-a", "disablesleep", "1"]) == 0
    }

    /// 덮개 닫힘 잠자기 끄기(true)/되돌리기(false)
    static func setLidSleepDisabled(_ on: Bool) -> Bool {
        runCommand("/usr/bin/sudo", ["-n", pmsetPath, "-a", "disablesleep", on ? "1" : "0"]) == 0
    }

    private static func rootDomainBool(_ key: String) -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        guard let v = IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        return (v as? NSNumber)?.boolValue
    }

    static func sleepDisabled() -> Bool? {
        if let flag = rootDomainBool("SleepDisabled") { return flag }
        let lines = runOutput(pmsetPath, ["-g"]).split(separator: "\n")
        for line in lines {
            let pair = line.split(whereSeparator: { $0.isWhitespace })
            if pair.count == 2, pair[0] == "SleepDisabled", let flag = Int(pair[1]) { return flag != 0 }
        }
        return nil
    }
    static func isLidClosed() -> Bool { rootDomainBool("AppleClamshellState") ?? false }

    static func hasExternalDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return true }
        guard count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return true }
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    /// (배터리 %, 충전기 연결 여부). 배터리가 없으면 nil
    static func battery() -> (percent: Int, onAC: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for src in list {
            guard let d = IOPSGetPowerSourceDescription(info, src)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
            let max = d[kIOPSMaxCapacityKey] as? Int ?? 100
            let onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            return (max > 0 ? cur * 100 / max : cur, onAC)
        }
        return nil
    }

    /// 배터리가 없는 맥(데스크톱)은 늘 충전기 연결로 본다
    static func onAC() -> Bool { battery()?.onAC ?? true }

    static func batteryLow() -> Bool {
        guard let b = battery() else { return false }
        return !b.onAC && b.percent < batteryLimit
    }

    /// macOS가 "뜨겁다"고 판단한 상태(serious 이상)
    static func isHot() -> Bool {
        let s = ProcessInfo.processInfo.thermalState
        return s == .serious || s == .critical
    }

    static func sleepNow() { runCommand(pmsetPath, ["sleepnow"]) }

    /// 전원(충전기 연결·분리) 변화를 바로 알려 준다
    static func watchPowerSource() {
        let callback: IOPowerSourceCallbackType = { _ in
            NotificationCenter.default.post(name: powerChanged, object: nil)
        }
        if let src = IOPSNotificationCreateRunLoopSource(callback, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        }
    }
}

// MARK: - 관리자 권한 등록/해제 (macOS 비밀번호 창은 사용자가 직접 입력)

enum Permission {
    static func runAsAdmin(_ shell: String, prompt: String) -> Bool {
        let source = "do shell script \"\(shell)\" with prompt \"\(prompt)\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&err)
        return err == nil
    }

    static func install() -> Bool {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return false }
        let rule = "\(user) ALL=(root) NOPASSWD: \(pmsetPath) -a disablesleep 0, \(pmsetPath) -a disablesleep 1\n"
        let tmp = (NSTemporaryDirectory() as NSString).appendingPathComponent("lidawake.sudoers")
        do { try rule.write(toFile: tmp, atomically: true, encoding: .utf8) } catch { return false }
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let shell = "/usr/sbin/visudo -cf '\(tmp)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp)' \(sudoersPath)"
        return runAsAdmin(shell, prompt: "깨어있기: 덮개를 닫아도 계속 실행하는 기능(pmset disablesleep)을 비밀번호 없이 쓰도록 한 번 등록합니다.")
            && Power.hasPermission()
    }

    static func uninstall() -> Bool {
        runAsAdmin("/bin/rm -f \(sudoersPath)",
                   prompt: "깨어있기: 등록한 관리자 권한을 해제합니다.")
    }
}

// MARK: - 알림: 맥 경고음·음성 + 휴대폰 푸시(ntfy)
// 덮개가 닫혀 있으면 화면 알림은 볼 수 없어서 소리와 휴대폰으로 알린다.

enum Alerts {
    static let ntfyServer = "https://ntfy.sh"

    /// 한국어 음성(있으면 Yuna, 없으면 처음 찾은 ko_KR 음성)
    static let koreanVoice: String? = {
        let lines = runOutput("/usr/bin/say", ["-v", "?"]).split(separator: "\n").map(String.init)
        let ko = lines.filter { $0.contains("ko_KR") }
        if let yuna = ko.first(where: { $0.hasPrefix("Yuna") }) { return voiceName(yuna) }
        return ko.first.map(voiceName)
    }()

    private static func voiceName(_ line: String) -> String {
        // "Eddy (한국어(한국))      ko_KR    # ..." → "Eddy (한국어(한국))"
        let beforeLocale = line.components(separatedBy: "ko_KR").first ?? line
        return beforeLocale.trimmingCharacters(in: .whitespaces)
    }

    /// 경고음 후 음성으로 읽는다 (백그라운드)
    static func speak(_ text: String) {
        NSSound(named: "Sosumi")?.play()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
            var args = [String]()
            if let v = koreanVoice { args += ["-v", v] }
            runCommand("/usr/bin/say", args + [text])
        }
    }

    /// 무작위 주제 이름 (남이 짐작할 수 없게)
    static func randomTopic() -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return "lidawake-" + String((0..<16).map { _ in chars.randomElement()! })
    }

    static func validTopic(_ t: String) -> Bool {
        t.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression) != nil
    }

    /// ntfy로 휴대폰에 보낸다. done은 성공 여부와 함께 메인에서 불린다(최대 8초)
    static func push(topic: String, title: String, message: String, priority: Int = 4,
                     actions: [[String:String]] = [], done: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard validTopic(topic), let url = URL(string: ntfyServer) else {
            if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done(false) } } }
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["topic": topic, "title": title, "message": message,
                                   "priority": priority, "tags": ["sunny"]]
        if !actions.isEmpty { body["actions"] = actions }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { _, resp, err in
            let ok = err == nil && ((resp as? HTTPURLResponse)?.statusCode ?? 0) == 200
            if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done(ok) } } }
        }.resume()
    }
}

// MARK: - 자동 켜기 대상 (앱·명령줄 도구·다운로드)

struct Trigger: Codable, Equatable {
    var id: String
    var name: String
    var bundleIDs: [String] = []
    /// 번들 ID나 앱 이름에 이 낱말이 들어가면 일치(대소문자 무시). 식별자를 모르는 앱용
    var nameContains: [String] = []
    /// 실행 파일 이름(명령줄 도구 포함, 소문자)
    var processNames: [String] = []
    var enabled = true
    var builtIn = false

    static let downloadsID = "downloads"

    static let defaults: [Trigger] = [
        Trigger(id: "claude", name: "Claude", bundleIDs: ["com.anthropic.claudefordesktop"],
                processNames: ["claude"], builtIn: true),
        Trigger(id: "codex", name: "Codex (ChatGPT)", bundleIDs: ["com.openai.codex", "com.openai.chat"],
                processNames: ["codex"], builtIn: true),
        Trigger(id: "gemini", name: "Gemini", nameContains: ["gemini"], processNames: ["gemini"], builtIn: true),
        Trigger(id: downloadsID, name: "다운로드 진행 중", builtIn: true),
    ]
}

enum Detect {
    /// 실행 중인 프로세스의 실행 파일 이름(소문자). node·bun·deno로 도는 명령줄 도구는 스크립트 이름도 넣는다
    static func processNames() -> Set<String> {
        var names = WorkMonitor.names()
        let runners: Set<String> = ["node", "bun", "deno"]
        guard !names.isDisjoint(with: runners) else { return names }
        for line in runOutput("/bin/ps", ["-U", NSUserName(), "-ww", "-o", "args="]).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2,
                  runners.contains((String(parts[0]) as NSString).lastPathComponent.lowercased()) else { continue }
            names.insert((String(parts[1]) as NSString).lastPathComponent.lowercased())
        }
        return names
    }

    /// ~/Downloads에서 최근 10분 안에 내용이 바뀐 받는 중 파일이 있는가 (Chrome·Edge·Safari·Firefox 등)
    static func downloadInProgress() -> Bool {
        let fm = FileManager.default
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let exts: Set<String> = ["crdownload", "download", "part", "partial", "opdownload"]
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                      options: [.skipsHiddenFiles]) else { return false }
        let cutoff = Date().addingTimeInterval(-600)
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
        }
        for item in items where exts.contains(item.pathExtension.lowercased()) {
            var latest = modified(item)
            // Safari의 .download는 폴더라 안쪽 파일의 시각을 본다
            if let inner = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: keys, options: []) {
                for f in inner { latest = max(latest, modified(f)) }
            }
            if latest > cutoff { return true }
        }
        return false
    }

    /// 실행 중인 앱 정보(메인 스레드에서 모은다)
    struct AppSnapshot: Sendable {
        var bundles: Set<String>
        var words: [String]
    }

    @MainActor
    static func appSnapshot() -> AppSnapshot {
        let apps = NSWorkspace.shared.runningApplications
        return AppSnapshot(bundles: Set(apps.compactMap(\.bundleIdentifier)),
                           words: apps.map { (($0.bundleIdentifier ?? "") + " " + ($0.localizedName ?? "")).lowercased() })
    }

    /// 지금 조건이 맞는 대상의 이름들. 프로세스 목록·다운로드 폴더를 읽으므로 백그라운드에서 부른다
    /// (다운로드 폴더 첫 접근 때 macOS 허용 창이 뜨면 대답할 때까지 이 호출이 멈춘다)
    static func matching(_ triggers: [Trigger], apps: AppSnapshot) -> [String] {
        let enabled = triggers.filter(\.enabled)
        guard !enabled.isEmpty else { return [] }
        let bundles = apps.bundles
        let appWords = apps.words
        let needProcs = enabled.contains { !$0.processNames.isEmpty && !($0.bundleIDs.contains(where: bundles.contains)) }
        let procs = needProcs ? processNames() : []
        var hits: [String] = []
        for t in enabled {
            if t.id == Trigger.downloadsID { continue }  // 다운로드는 따로 확인 (evaluateAuto)
            let hit = t.bundleIDs.contains(where: bundles.contains)
                || t.nameContains.contains { w in appWords.contains { $0.contains(w.lowercased()) } }
                || t.processNames.contains(where: procs.contains)
            if hit { hits.append(t.name) }
        }
        return hits
    }
}

// MARK: - 위치: 메뉴 막대 오른쪽(기본) 또는 노치 왼쪽
// 노치 왼쪽은 NSStatusItem이 갈 수 없어 메뉴 막대 위에 작은 패널(창 레벨 statusBar)로 그린다.
// 사용량 위젯(usage-widgets-mac)이 노치 왼쪽에 있으면 그 왼쪽에 붙어 겹치지 않는다.

enum Placement: String { case right, notchLeft }

enum NotchGeo {
    static let gap: CGFloat = 6
    static let iconWidth: CGFloat = 30
    // usage-widgets-mac이 공유하는 위치 기록 (SharedPlacement)
    static let usageSuite = "com.kindsusu.usagebar.shared"
    static let usageChanged = Notification.Name("com.kindsusu.usagebar.placementChanged")
    static let usageApps: [(key: String, exec: String)] = [
        ("claude", "ClaudeUsageBar"), ("codex", "CodexUsageBar"), ("agy", "AgyUsageBar"),
    ]

    /// 노치가 있는 화면(내장 화면 우선). 없으면 nil → 오른쪽으로 대체
    static func notchScreen() -> NSScreen? {
        let notched = NSScreen.screens.filter { ($0.auxiliaryTopLeftArea?.width ?? 0) > 0 }
        let builtIn = notched.first { s in
            let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            return id.map { CGDisplayIsBuiltin($0) != 0 } ?? false
        }
        return builtIn ?? notched.first
    }

    static func notchLeftEdge(_ s: NSScreen) -> CGFloat? {
        guard let w = s.auxiliaryTopLeftArea?.width, w > 0 else { return nil }
        return s.frame.minX + w
    }

    static func menuBarHeight(_ s: NSScreen) -> CGFloat {
        let strip = s.frame.maxY - s.visibleFrame.maxY
        if strip > 0 { return strip }
        return s.safeAreaInsets.top > 0 ? s.safeAreaInsets.top : 24
    }

    private static func isRunning(_ pid: Int32, exec: String) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return false }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return true }
        return app.executableURL?.lastPathComponent == exec
    }

    /// 지금 노치 왼쪽에 떠 있는 사용량 위젯들이 차지한 폭(간격 포함)
    static func usageWidgetsOffset() -> CGFloat {
        CFPreferencesAppSynchronize(usageSuite as CFString)
        guard let d = UserDefaults(suiteName: usageSuite)?.dictionaryRepresentation() else { return 0 }
        var offset: CGFloat = 0
        for app in usageApps {
            guard (d["\(app.key).leftActive"] as? Bool) == true,
                  let pid = d["\(app.key).pid"] as? Int,
                  let w = d["\(app.key).width"] as? Double, w > 0,
                  isRunning(Int32(pid), exec: app.exec) else { continue }
            offset += CGFloat(w) + gap
        }
        return offset
    }

    static func panelFrame(_ s: NSScreen, width: CGFloat) -> NSRect? {
        guard let edge = notchLeftEdge(s) else { return nil }
        let h = menuBarHeight(s)
        return NSRect(x: edge - gap - usageWidgetsOffset() - width, y: s.frame.maxY - h, width: width, height: h)
    }
}

let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

/// 남은 시간 표기: 1:23 (시:분)
func timeLabel(_ end: Date) -> String {
    let left = max(0, Int(end.timeIntervalSinceNow.rounded(.up)))
    let minutes = (left + 59) / 60
    return String(format: "%d:%02d", minutes / 60, minutes % 60)
}

/// 노치 왼쪽 패널의 내용: 아이콘(과 남은 시간)을 그리고 클릭·⌘ 드래그를 받는다
final class NotchIconView: NSView {
    var symbol = "moon.zzz" { didSet { if oldValue != symbol { needsDisplay = true } } }
    var timeText: String? { didSet { needsDisplay = true } }
    var highlighted = false { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?
    var onDragMove: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 표시할 내용에 맞는 폭
    static func width(for text: String?) -> CGFloat {
        guard let text else { return NotchGeo.iconWidth }
        let w = (text as NSString).size(withAttributes: [.font: timeFont]).width
        return (NotchGeo.iconWidth + w + 6).rounded(.up)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { trackDrag(); return }
        onClick?()
    }
    override func rightMouseDown(with event: NSEvent) { onClick?() }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    /// ⌘ 드래그: 놓을 때까지 패널이 마우스를 따라간다. 3pt 미만 움직임은 무시
    private func trackDrag() {
        guard let window else { return }
        let startX = NSEvent.mouseLocation.x
        var moved = false
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let dx = NSEvent.mouseLocation.x - startX
            if event.type == .leftMouseUp { if moved { onDragEnd?() }; return }
            if abs(dx) >= 3 { moved = true }
            if moved { onDragMove?(dx) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // 완전 투명 픽셀은 클릭이 통과하므로 거의 안 보이는 색으로 전체를 칠한다
        NSColor.black.withAlphaComponent(0.004).setFill()
        bounds.fill()
        if highlighted {
            let h = min(bounds.height, 24)
            let r = NSRect(x: 0, y: ((bounds.height - h) / 2).rounded(), width: bounds.width, height: h)
            NSColor.labelColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        guard let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) else { return }
        let sz = sym.size
        let rect = NSRect(x: ((NotchGeo.iconWidth - sz.width) / 2).rounded(), y: ((bounds.height - sz.height) / 2).rounded(),
                          width: sz.width, height: sz.height)
        let tinted = NSImage(size: sz, flipped: false) { r in
            sym.draw(in: r)
            NSColor.labelColor.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect)
        if let timeText {
            let attrs: [NSAttributedString.Key: Any] = [.font: timeFont, .foregroundColor: NSColor.labelColor]
            let ts = (timeText as NSString).size(withAttributes: attrs)
            (timeText as NSString).draw(at: NSPoint(x: NotchGeo.iconWidth - 4, y: ((bounds.height - ts.height) / 2).rounded()),
                                        withAttributes: attrs)
        }
    }
}

// MARK: - 앱

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var notchPanel: NSPanel?
    private var notchView: NotchIconView?
    private var dragStartX: CGFloat?
    private var placementWork: DispatchWorkItem?
    private var appearanceWatch: NSKeyValueObservation?
    private let menu = NSMenu()
    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private let panel = PanelModel()
    private let popover = NSPopover()
    private let usage = UsageLog()
    private let shortcuts = GlobalShortcuts()
    private let smartActivity = SmartActivity()
    private var jobs: [JobIdentity] = []
    private var generation: UInt64 = 0
    private var pendingSleep: DispatchWorkItem?
    private var policy = NoticePolicy()
    private var forecastWarning = ForecastWarning()
    private var replyID: UUID?
    private var checkingReply = false
    private var linkedAt = Date()
    private var linkedCount = 0
    private var previousAC: Bool?
    private var warnedTimer = false
    private var assertionProblem = false
    private var others = ""
    private var queryingOthers = false
    private var reevaluate = false
    private var travel: Bool {
        get { defaults.bool(forKey: "travelMode") }
        set { defaults.set(newValue, forKey: "travelMode") }
    }
    private var smart: Bool {
        get { defaults.bool(forKey: "smartActivity") }
        set { defaults.set(newValue, forKey: "smartActivity") }
    }
    private lazy var lease = LidLease(owned: defaults.bool(forKey: "ownsSleepOverride"),
        read: Power.sleepDisabled,
        write: { Power.hasPermission() && Power.setLidSleepDisabled($0) },
        remember: { [weak self] value in
            self?.defaults.set(value, forKey: "ownsSleepOverride")
            self?.defaults.synchronize()
        })

    private var active = false
    private var endDate: Date?
    private var tick: Timer?
    private var termSource: DispatchSourceSignal?
    private let defaults = UserDefaults.standard

    /// 자동 켜기로 켜진 상태인가 (손으로 켜면 false)
    private var autoStarted = false
    /// 조건이 맞아 켜지게 한 대상들 (메뉴 표시용)
    private var autoReasons: [String] = []
    /// 손으로 끄거나 시간·배터리·발열로 꺼진 뒤, 대상이 모두 사라질 때까지 자동으로 다시 켜지 않음
    private var suppressAuto = false
    /// 마지막으로 앱이 스스로 끈 이유와 시각 (메뉴 표시용)
    private var lastAutoOff: String?

    // MARK: 설정

    private func flag(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }

    private var lidMode: Bool {
        get { flag("lidMode", true) }
        set { defaults.set(newValue, forKey: "lidMode") }
    }
    private var lidOnlyOnAC: Bool {
        get { flag("lidOnlyOnAC", false) }
        set { defaults.set(newValue, forKey: "lidOnlyOnAC") }
    }
    private var keepDisplay: Bool {
        get { flag("keepDisplay", false) }
        set { defaults.set(newValue, forKey: "keepDisplay") }
    }
    private var batteryGuard: Bool {
        get { flag("batteryGuard", true) }
        set { defaults.set(newValue, forKey: "batteryGuard") }
    }
    private var heatGuard: Bool {
        get { flag("heatGuard", true) }
        set { defaults.set(newValue, forKey: "heatGuard") }
    }
    private var showTime: Bool {
        get { flag("showTime", true) }
        set { defaults.set(newValue, forKey: "showTime") }
    }
    private var autoMode: Bool {
        get { flag("autoMode", true) }
        set { defaults.set(newValue, forKey: "autoMode") }
    }
    private var warnEnabled: Bool {
        get { flag("warnEnabled", true) }
        set { defaults.set(newValue, forKey: "warnEnabled") }
    }
    private var soundEnabled: Bool {
        get { flag("soundEnabled", true) }
        set { defaults.set(newValue, forKey: "soundEnabled") }
    }
    /// ntfy 주제 이름. 이 맥의 설정에만 저장된다
    private var ntfyTopic: String {
        get { defaults.string(forKey: "ntfyTopic") ?? "" }
        set { replyID = nil; defaults.set(newValue, forKey: "ntfyTopic") }
    }
    /// 미리 알림을 이미 보냈는가 (조건이 풀리면 다시 보낼 수 있게 초기화)
    private var warnedBattery = false
    private var warnedHeat = false
    private var warnLevel: Int { batteryLimit + 5 }

    private var placement: Placement {
        get { Placement(rawValue: defaults.string(forKey: "placement") ?? "") ?? .right }
        set { defaults.set(newValue.rawValue, forKey: "placement") }
    }
    private var triggers: [Trigger] {
        get {
            guard let data = defaults.data(forKey: "triggers"),
                  var list = try? JSONDecoder().decode([Trigger].self, from: data) else { return Trigger.defaults }
            // 새 버전에서 기본 대상이 늘면 뒤에 붙인다
            for d in Trigger.defaults where !list.contains(where: { $0.id == d.id }) { list.append(d) }
            return list
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "triggers") }
    }

    // MARK: 시작·종료

    func applicationDidFinishLaunching(_ notification: Notification) {
        // kill(SIGTERM)으로 끝날 때도 정상 종료 절차(설정 되돌리기)를 거치게 한다
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { NSApp.terminate(nil) }
        src.resume()
        termSource = src

        // 이전 버전의 켜진 세션은 설치 도중 한 번만 명시적으로 인계한다.
        let resume = CommandLine.arguments.contains("--resume-awake") && !travel
        if !resume { syncLid(force: true) }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "LidAwake"  // ⌘ 드래그로 옮긴 오른쪽 순서를 macOS가 기억
        statusItem.button?.imagePosition = .imageLeading
        menu.delegate = self
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        panel.send = { [weak self] action in
            DispatchQueue.main.async { self?.handle(action) }
        }
        let host = NSHostingController(rootView: AwakePanel(model: panel))
        host.sizingOptions = []
        popover.behavior = .transient
        popover.contentViewController = host
        popover.contentSize = AwakePanel.size
        if defaults.bool(forKey: "hotkeys") { registerKeys(silent: true) }
        previousAC = Power.battery()?.onAC
        if resume && !activate(resume: true) { syncLid(force: true) }
        sampleUsage()
        updateIcon()
        observeChanges()
        Power.watchPowerSource()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.periodicCheck() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tick = timer

        if !Power.hasPermission() && !defaults.bool(forKey: "askedPermission") {
            defaults.set(true, forKey: "askedPermission")
            DispatchQueue.main.async { self.offerPermission(first: true) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.evaluateAuto() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        tick?.invalidate()
        shortcuts.stop()
        stopSession()
        if lease.restoring { syncLid(force: true) }
        defaults.synchronize()
    }

    private func observeChanges() {
        let nc = NotificationCenter.default
        DistributedNotificationCenter.default().addObserver(forName: NotchGeo.usageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePlacement() }
        }
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePlacement() }
        }
        nc.addObserver(forName: powerChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.powerSourceChanged() }
        }
        nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.periodicCheck() }
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelSleep(); self?.periodicCheck(); self?.schedulePlacement() }
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedulePlacement() }
            }
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.schedulePlacement()
                    self?.evaluateAuto()
                }
            }
        }
        appearanceWatch = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.notchPanel?.appearance = self?.menuBarAppearance } }
        }
    }

    // MARK: 세션과 전원
    private var cutoff: String? {
        SessionPolicy.cutoff(low: Power.batteryLow(), hot: Power.isHot(),
                             guardBattery: batteryGuard, guardHeat: heatGuard)
    }

    private func sampleUsage() {
        let b = Power.battery()
        usage.sample(active: active, percent: b?.percent, onAC: b?.onAC ?? true)
    }

    private func cancelSleep() {
        generation &+= 1
        pendingSleep?.cancel()
        pendingSleep = nil
    }

    /// 수동·자동·작업 연결이 똑같은 보호 조건을 거친다. 사용자 확인 창에서 돌아온 뒤 다시 검사한다.
    @discardableResult
    private func activate(minutes: Int? = nil, auto: Bool = false, linked: [JobIdentity] = [],
                          resume: Bool = false) -> Bool {
        guard !travel, !lease.restoring else { return false }
        if !auto && !resume && lidMode && cutoff == nil && !Power.hasPermission() {
            if !offerPermission(first: false) {
                alert("덮개 유지 권한 없음", "덮개를 열어 둔 동안의 잠자기만 방지할 수 있습니다.")
            }
        }
        if let reason = cutoff {
            if active { deactivate(reason: reason, safety: true) }
            if !auto && !resume { alert("보호 기능 작동 중", "\(reason) 상태가 해제된 후 다시 켜세요.") }
            return false
        }
        guard hasAssertion || applyAssertion() else {
            assertionProblem = true
            usage.record("잠자기 방지 요청 실패")
            updateIcon()
            return false
        }
        cancelSleep()
        assertionProblem = false
        endDate = minutes.map { Date().addingTimeInterval(Double($0)*60) }
        warnedTimer = false
        autoStarted = auto
        if !auto { suppressAuto = false; autoReasons = [] }
        jobs = linked
        linkedAt = Date()
        linkedCount = linked.count
        replyID = nil
        active = true
        sampleUsage()
        syncLid(force: true)
        usage.record(resume ? "업데이트 전 보호 이어받음" : !jobs.isEmpty ? "작업 \(jobs.count)개 연결" :
                        auto ? "자동 켜기" : minutes != nil ? "타이머 시작" : "직접 켜기")
        updateIcon()
        return true
    }

    /// 교체할 잠금을 먼저 잡아 기존 잠금이 끊어지지 않게 한다.
    @discardableResult
    private func applyAssertion() -> Bool {
        let type = keepDisplay ? "PreventUserIdleDisplaySleep" : "PreventUserIdleSystemSleep"
        var fresh: IOPMAssertionID = 0
        guard IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "LidAwake" as CFString, &fresh) == kIOReturnSuccess else { return false }
        if hasAssertion { IOPMAssertionRelease(assertionID) }
        assertionID = fresh
        hasAssertion = true
        return true
    }

    private var wantsLid: Bool { active && lidMode && (!lidOnlyOnAC || Power.onAC()) }

    private func syncLid(force: Bool = false) {
        let before = lease.restoring
        let ok = lease.reconcile(want: wantsLid, force: force)
        if !before && lease.restoring {
            usage.record("잠자기 설정 복구 실패")
            notify(.restore, title:"깨어있기 복구 확인 필요", message:"잠자기 방지 해제를 확인할 수 없습니다. 맥에서 복구를 다시 시도하세요.", speech:"잠자기 설정 복구를 확인하세요")
        }
        if before && !lease.restoring && ok { usage.record("잠자기 설정 재확인 완료") }
    }

    private func stopSession() {
        replyID = nil
        forecastWarning = ForecastWarning()
        cancelSleep()
        if hasAssertion { IOPMAssertionRelease(assertionID); hasAssertion = false }
        active = false
        autoStarted = false
        endDate = nil
        jobs = []
        autoReasons = []
        syncLid(force: true)
        sampleUsage()
    }

    private func deactivate(reason: String? = nil, safety: Bool = false) {
        guard active else { return }
        let wasOurs = lease.owned
        stopSession()
        if autoMode && (reason != "자동 켜기 대상 종료") { suppressAuto = true }
        let why = reason ?? "직접 끄기"
        usage.record(why)
        if let reason {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            lastAutoOff = "\(reason) (\(f.string(from: Date())))"
        }
        if safety {
            if warnEnabled {
                notify(.cutoff, title: "깨어있기 보호 작동", message: "\(why) 때문에 잠자기 방지를 해제합니다.",
                       speech: "\(why) 때문에 깨어있기를 끕니다")
            }
            // 알림 서버의 응답과 무관하게 한 번만 결정한다. 일반 종료는 다른 앱의 작업을 강제 중단하지 않는다.
            if wasOurs && Power.isLidClosed() && !Power.hasExternalDisplay() {
                let token = generation
                let work = DispatchWorkItem { [weak self] in
                    guard let self, SessionPolicy.sleepAllowed(original: token, current: self.generation,
                        active: self.active, lidClosed: Power.isLidClosed(),
                        external: Power.hasExternalDisplay(), disabled: Power.sleepDisabled(),
                        cutoffStillApplies: self.cutoff != nil) else { return }
                    Power.sleepNow()
                }
                pendingSleep = work
                DispatchQueue.main.asyncAfter(deadline: .now() + (warnEnabled && soundEnabled ? 3 : 0), execute: work)
            }
        }
        updateIcon()
    }

    private func notify(_ kind: NoticeKind, title: String, message: String, speech: String) {
        let level = defaults.integer(forKey: kind.key("priority"))
        guard let delivery = policy.delivery(kind, enabled: warnEnabled && flag(kind.key("enabled"), true),
            sound: soundEnabled && flag(kind.key("sound"), true), priority: level,
            deduplicate: flag("deduplicateAlerts", true), quiet: flag("quietAlerts", false)) else { return }
        if delivery.sound { Alerts.speak(speech) }
        guard Alerts.validTopic(ntfyTopic) else { return }
        var actions: [[String:String]] = []
        if kind == .timer && replyFolder != nil {
            let id = UUID()
            replyID = id
            actions = TimerReply.allCases.map { $0.action(for:id) }
        }
        Alerts.push(topic: ntfyTopic, title: title, message: message, priority: delivery.priority, actions: actions)
    }

    private var replyFolder: URL? {
        guard let path = defaults.string(forKey: "timerReplyDirectory"), path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func checkReply() {
        guard let id = replyID, !checkingReply, let dir = replyFolder, let end = endDate,
              end.timeIntervalSinceNow <= 600, end > Date(), warnEnabled, flag(NoticeKind.timer.key("enabled"),true) else { return }
        checkingReply = true
        DispatchQueue.global(qos: .utility).async {
            let reply = TimerReply.match(in: dir, id: id)
            DispatchQueue.main.async {
                self.checkingReply = false
                guard let reply, self.replyID == id, self.replyFolder == dir, self.warnEnabled,
                      self.flag(NoticeKind.timer.key("enabled"),true), self.active, !self.travel,
                      self.jobs.isEmpty, self.endDate == end, end > Date(), end.timeIntervalSinceNow <= 600,
                      !self.lease.restoring, self.cutoff == nil else { return }
                self.replyID = nil
                switch reply {
                case .extend: self.handle("extend:30")
                case .stop: self.deactivate(reason: "휴대폰에서 타이머 종료")
                }
            }
        }
    }

    @objc private func pairTimer() {
        if replyFolder != nil {
            guard confirm("휴대폰 타이머 연결 해제", "동기화 폴더는 유지하고 현재 알림의 버튼을 무효화합니다.", "연결 해제") else { return }
            replyID = nil
            defaults.removeObject(forKey: "timerReplyDirectory")
            return
        }
        guard Alerts.validTopic(ntfyTopic) else { alert("휴대폰 알림 설정 필요", "먼저 ntfy 주제를 설정하세요."); return }
        guard confirm("iPhone 단축어로 타이머 제어", "본인만 접근하는 동기화 폴더를 선택하세요. 이 폴더에 쓸 수 있는 다른 사람에게 권한을 주지 마세요. LidAwakeExtend와 LidAwakeStop 단축어는 확인 후 입력값을 같은 이름의 .txt 파일로 저장해야 합니다. 다음 종료 예고부터 적용합니다.", "폴더 선택") else { return }
        let picker = NSOpenPanel()
        picker.title = "본인 전용 동기화 폴더 선택"
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        if picker.runModal() == .OK, let folder = picker.url {
            defaults.set(folder.standardizedFileURL.path, forKey:"timerReplyDirectory")
        }
    }

    private func addNoticePreferences(to m: NSMenu) {
        for kind in NoticeKind.allCases {
            let group = NSMenuItem(title: kind.title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            func option(_ title: String, key: String, fallback: Bool) {
                let i = item(title, #selector(changeAlert(_:)), on: flag(key, fallback))
                i.representedObject = key
                sub.addItem(i)
            }
            option("알림 받기", key:kind.key("enabled"), fallback:true)
            option("맥에서 경고음·음성", key:kind.key("sound"), fallback:true)
            sub.addItem(.separator())
            let value = defaults.integer(forKey: kind.key("priority"))
            for (index,name) in ["최소","낮음","보통","높음","긴급"].enumerated() {
                let level = index + 1
                let i = item("휴대폰 중요도 · " + name, #selector(changeAlert(_:)), tag:level,
                             on:(value == 0 ? kind.standardPriority : value) == level)
                i.representedObject = kind.key("priority")
                sub.addItem(i)
            }
            group.submenu = sub
            m.addItem(group)
        }
        m.addItem(.separator())
        for (key,title,initial) in [("deduplicateAlerts","같은 경고 5분간 중복 방지",true),
                                    ("quietAlerts","야간 무음 (22시–07시)",false)] {
            let option = item(title, #selector(changeAlert(_:)), on:flag(key,initial))
            option.representedObject = key
            m.addItem(option)
        }
        m.addItem(note("보호 작동·복구 실패는 야간 무음 제외"))
        m.addItem(item(replyFolder == nil ? "휴대폰 타이머 연결…" : "휴대폰 타이머 연결 해제…", #selector(pairTimer)))
    }

    @objc private func changeAlert(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        if sender.tag > 0 { defaults.set(sender.tag, forKey:key) }
        else { defaults.set(sender.state != .on, forKey:key) }
        if key == NoticeKind.timer.key("enabled") { replyID = nil }
    }

    /// 꺼지기 전 미리 알림 (배터리 25%, 발열 '따뜻함')
    private func checkWarnings() {
        guard active, warnEnabled else { return }
        if let b = Power.battery(), batteryGuard {
            if b.onAC || b.percent > warnLevel { warnedBattery = false }
            else if !warnedBattery && b.percent >= batteryLimit {
                warnedBattery = true
                notify(.battery, title: "깨어있기: 배터리 \(b.percent)%",
                       message: "배터리가 \(batteryLimit)% 아래로 내려가면 깨어있기가 꺼지고, 덮개가 닫혀 있으면 맥이 잠듭니다. 충전기를 연결하면 계속 켜져 있습니다.",
                       speech: "배터리 \(b.percent)퍼센트. 곧 깨어있기가 꺼집니다")
            }
        }
        if heatGuard {
            let s = ProcessInfo.processInfo.thermalState
            if s == .nominal { warnedHeat = false }
            else if s == .fair && !warnedHeat {
                warnedHeat = true
                notify(.heat, title: "깨어있기: 맥이 따뜻해지는 중",
                       message: "더 뜨거워지면 깨어있기가 꺼지고, 덮개가 닫혀 있으면 맥이 잠듭니다. 가방 속이라면 꺼내 두세요.",
                       speech: "맥이 따뜻해지고 있습니다. 더 뜨거워지면 깨어있기가 꺼집니다")
            }
        }
    }

    private func powerSourceChanged() {
        if !Power.isLidClosed() || Power.hasExternalDisplay() || cutoff == nil { cancelSleep() }
        periodicCheck()
    }

    private func periodicCheck() {
        if active {
            if let reason = cutoff { deactivate(reason: reason, safety: true); return }
            if let end = endDate, Date() >= end { deactivate(reason: "시간 종료"); return }
            if !jobs.isEmpty {
                let count = jobs.count
                jobs = jobs.filter { WorkMonitor.isRunning($0) }
                if jobs.isEmpty {
                    let seconds = max(0, Int(Date().timeIntervalSince(linkedAt)))
                    let duration = seconds < 60 ? "\(seconds)초" : "\(seconds/60)분 \(seconds%60)초"
                    deactivate(reason: "연결한 작업 모두 완료")
                    notify(.jobs, title:"연결한 작업 종료", message:"작업 \(linkedCount)개가 모두 종료됐습니다. 연결 후 \(duration) 경과. 성공 여부는 작업 결과를 확인하세요.", speech:"연결한 작업이 모두 종료됐습니다")
                    return
                }
                if count != jobs.count { usage.record("작업 완료 · \(jobs.count)개 남음") }
            }
            if let end = endDate, end.timeIntervalSinceNow <= 600, !warnedTimer {
                warnedTimer = true
                usage.record("타이머 종료 10분 전")
                if warnEnabled {
                    notify(.timer, title: "깨어있기 종료 예정", message: "10분 안에 종료됩니다. 메뉴에서 15분 또는 30분 연장할 수 있습니다.",
                           speech: "깨어있기가 10분 안에 종료됩니다")
                }
            }
            checkWarnings()
        }
        let ac = Power.battery()?.onAC
        let lostLid = active && lidMode && lidOnlyOnAC && previousAC == true && ac == false && lease.owned
        if let ac { previousAC = ac }
        syncLid()
        if lostLid && lease.actual == false {
            notify(.unplug, title:"충전기 분리", message:"덮개 유지가 해제됐습니다. 덮개를 닫으면 잠들 수 있습니다.", speech:"충전기가 분리되어 덮개 유지가 해제됐습니다")
        }
        sampleUsage()
        if active && batteryGuard && forecastWarning.shouldSend(usage.minutesToLimit), let minutes = usage.minutesToLimit {
            notify(.estimate, title:"배터리 사용 시간 예측", message:"최근 소모량 기준 20%까지 약 \(minutes)분 남았습니다.", speech:"배터리 20퍼센트까지 약 \(minutes)분 남았습니다")
        }
        if active { checkReply() }
        if travel && popover.isShown { readOtherAssertions() }
        evaluateAuto()
        updateIcon()
    }

    /// 앱·다운로드 감지는 백그라운드에서 하고, 결과로 켜고 끄는 것은 메인에서 한다
    private let detectQueue = DispatchQueue(label: "lidawake.detect")
    private var detecting = false


    /// 다운로드 폴더 확인은 따로 돈다: 첫 접근 때 macOS 허용 창이 뜨면 대답할 때까지 멈추므로
    /// 앱 감지까지 같이 멈추지 않게 한다. 결과가 바뀌면 다시 평가한다
    private let downloadQueue = DispatchQueue(label: "lidawake.downloads")
    private var checkingDownloads = false
    private var downloadHit = false

    private func evaluateAuto() {
        if active && !autoStarted { return }
        guard autoMode && !travel else { applyAuto([]); return }
        let list = triggers
        let wantDownloads = list.contains { $0.id == Trigger.downloadsID && $0.enabled }
        if wantDownloads && !checkingDownloads {
            checkingDownloads = true
            downloadQueue.async {
                let d = Detect.downloadInProgress()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.checkingDownloads = false
                        let changed = d != self.downloadHit
                        self.downloadHit = d
                        if changed { self.evaluateAuto() }
                    }
                }
            }
        }
        guard !detecting else { reevaluate = true; return }
        detecting = true
        let apps = Detect.appSnapshot()
        let useSmart = smart
        let activity = smartActivity
        detectQueue.async {
            let ai: Set<String> = ["claude","codex","gemini"]
            let ordinary = useSmart ? list.filter { !ai.contains($0.id) } : list
            var matched = Detect.matching(ordinary, apps: apps)
            if useSmart {
                let ids = activity.activeIDs()
                matched += list.filter { $0.enabled && ids.contains($0.id) }.map(\.name)
            } else { activity.reset() }
            let result = matched
            DispatchQueue.main.async {
                self.detecting = false
                if self.reevaluate || self.smart != useSmart || self.triggers != list {
                    self.reevaluate = false
                    self.evaluateAuto()
                    return
                }
                let hits = result + (wantDownloads && self.downloadHit ? ["다운로드"] : [])
                self.applyAuto(self.autoMode && !self.travel ? hits : [])
            }
        }
    }

    /// 앱·다운로드 감지 결과에 따라 자동으로 켜고 끈다
    private func applyAuto(_ hits: [String]) {
        if hits.isEmpty {
            suppressAuto = false
            if active && autoStarted { deactivate(reason: "자동 켜기 대상 종료") }
            return
        }
        if active {
            if autoStarted && autoReasons != hits { autoReasons = hits; updateIcon() }
            return
        }
        guard !suppressAuto, !travel, cutoff == nil else { return }
        if activate(auto: true) { autoReasons = hits; updateIcon() }
    }

    // MARK: 권한

    @discardableResult
    private func offerPermission(first: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "관리자 권한 한 번 등록"
        a.informativeText = """
        덮개를 닫아도 계속 실행하려면 맥의 잠자기 설정(pmset disablesleep)을 바꿔야 합니다.
        지금 한 번만 비밀번호를 입력하면, 이후에는 이 앱이 그 설정 하나만 비밀번호 없이 켜고 끌 수 있습니다.
        메뉴의 '관리자 권한 해제'로 언제든 지울 수 있습니다.
        """
        a.addButton(withTitle: "등록")
        a.addButton(withTitle: first ? "나중에" : "취소")
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        let ok = Permission.install()
        if !ok { alert("등록하지 못했습니다", "비밀번호 창을 취소했거나 등록 중 오류가 났습니다.") }
        if ok { syncLid(force: true); updateIcon() }
        return ok
    }

    private func alert(_ title: String, _ body: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.runModal()
    }

    // MARK: 아이콘·남은 시간

    private var timeText: String? {
        guard active, showTime, let end = endDate else { return nil }
        return timeLabel(end)
    }

    private func updateIcon() {
        let d = snapshot()
        panel.data = d
        let tip = d.title + " · " + d.detail
        let img = NSImage(systemSymbolName: d.symbol, accessibilityDescription: tip)
        img?.isTemplate = true
        if let button = statusItem?.button {
            button.image = img
            button.toolTip = tip
            if let t = timeText {
                button.attributedTitle = NSAttributedString(string: " " + t, attributes: [.font: timeFont])
            } else {
                button.title = ""
            }
        }
        if let v = notchView {
            v.symbol = d.symbol
            v.timeText = timeText
            v.toolTip = tip
            v.setAccessibilityLabel(tip + (timeText.map { ", 남은 시간 \($0)" } ?? ""))
        }
        applyPlacement()
    }

    // MARK: 위치

    /// 위치 다시 계산(사용량 위젯이 움직일 시간을 조금 준다)
    private func schedulePlacement() {
        placementWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.applyPlacement() } }
        placementWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private var menuBarAppearance: NSAppearance? {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSAppearance(named: dark ? .vibrantDark : .vibrantLight)
    }

    private func ensureNotchPanel() -> NSPanel {
        if let p = notchPanel { return p }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: NotchGeo.iconWidth, height: 24),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isMovable = false
        p.ignoresMouseEvents = false
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let v = NotchIconView(frame: p.contentRect(forFrameRect: p.frame))
        v.autoresizingMask = [.width, .height]
        v.symbol = panel.data.symbol
        v.timeText = timeText
        v.onClick = { [weak self] in self?.togglePanel() }
        v.onDragMove = { [weak self] dx in self?.dragPanel(dx) }
        v.onDragEnd = { [weak self] in self?.dropPanel() }
        p.contentView = v
        notchPanel = p
        notchView = v
        return p
    }

    private func applyPlacement() {
        guard statusItem != nil, dragStartX == nil else { return }
        let width = NotchIconView.width(for: timeText)
        if placement == .notchLeft, let s = NotchGeo.notchScreen(), let frame = NotchGeo.panelFrame(s, width: width) {
            let p = ensureNotchPanel()
            statusItem.isVisible = false
            p.appearance = menuBarAppearance
            if p.frame != frame { p.setFrame(frame, display: true) }
            if !p.isVisible { p.orderFrontRegardless() }
        } else {
            notchPanel?.orderOut(nil)
            statusItem.isVisible = true
        }
    }

    private func dragPanel(_ dx: CGFloat) {
        guard let p = notchPanel, let s = NotchGeo.notchScreen() else { return }
        if dragStartX == nil { dragStartX = p.frame.minX }
        let x = min(max(dragStartX! + dx, s.frame.minX), s.frame.maxX - p.frame.width)
        p.setFrameOrigin(NSPoint(x: x, y: p.frame.minY))
    }

    /// 노치 위나 그 오른쪽에 놓으면 오른쪽(일반 메뉴 막대 아이콘)으로, 그 밖이면 제자리로
    private func dropPanel() {
        defer { dragStartX = nil; applyPlacement() }
        guard let p = notchPanel, let s = NotchGeo.notchScreen(), let edge = NotchGeo.notchLeftEdge(s) else { return }
        if p.frame.midX >= edge { placement = .right }
    }

    // MARK: 메뉴

    func menuWillOpen(_ menu: NSMenu) { if menu === self.menu { rebuildMenu() } }

    // MARK: 메뉴 막대·프로필·작업 선택
    private var currentProfile: AwakeProfile {
        AwakeProfile(lid: lidMode, onlyAC: lidOnlyOnAC, display: keepDisplay, auto: autoMode, smart: smart)
    }
    private func profile(_ name: String) -> AwakeProfile? {
        if let bytes = defaults.data(forKey: "profile." + name),
           let value = try? JSONDecoder().decode(AwakeProfile.self, from: bytes) { return value }
        return AwakeProfile.defaults[name]
    }
    private var profileLabel: String {
        guard let name = defaults.string(forKey: "lastProfile"), profile(name) == currentProfile else { return "사용자 설정" }
        return name
    }

    private func snapshot() -> PanelData {
        var d = PanelData()
        d.active = active
        d.display = keepDisplay
        d.needsRecovery = lease.restoring
        d.travel = travel
        d.estimate = usage.estimate
        d.history = usage.history
        d.today = usage.today
        d.smart = smart
        d.hotkeys = defaults.bool(forKey: "hotkeys")
        d.profile = profileLabel
        for name in AwakeProfile.names { d.profileSummaries[name] = profile(name)?.summary }
        d.jobs = jobs.map { "\($0.name) · \($0.pid)" }
        d.mode = !active ? "off" : !jobs.isEmpty ? "jobs" : endDate != nil ? "timer" : autoStarted ? "auto" : "manual"
        d.otherAwake = others
        d.protection = [batteryGuard ? "20% 미만" : "배터리 끔", heatGuard ? "심한 발열" : "발열 끔"].joined(separator: " · ")
        if autoStarted {
            d.autoReason = autoReasons.isEmpty ? "감지 중" : autoReasons.joined(separator: ", ") + (smart ? " · 활동 추정" : " 실행 중")
        }
        if !active {
            d.autoReason = suppressAuto && autoMode ? "현재 감지 대상이 끝날 때까지 자동 켜기 일시 중지" :
                (lastAutoOff.map { "마지막 종료 · \($0)" } ?? "")
        }
        if let date = endDate {
            let minutes = max(0, Int(ceil(date.timeIntervalSinceNow/60)))
            d.remainingMinutes = minutes
            d.timeLeft = minutes < 60 ? "\(minutes)분" : timeLabel(date)
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M월 d일 HH:mm"
            d.endLabel = "\(f.string(from: date)) 종료 예정" + (minutes <= 10 ? " · 곧 종료됩니다" : "")
        }
        if lease.restoring {
            d.title = "설정 복구 필요"; d.detail = "덮개 설정 해제를 확인하지 못함"; d.warning = true
            d.symbol = "exclamationmark.triangle.fill"
        } else if travel {
            d.title = "이동 모드"; d.detail = "이 앱의 잠자기 방지 해제됨"; d.symbol = "bag.fill"
            d.warning = !others.isEmpty && !others.contains("감지되지 않았습니다")
        } else if assertionProblem {
            d.title = "잠자기 방지 실패"; d.detail = "다시 켜서 확인하세요"; d.warning = true
            d.symbol = "exclamationmark.triangle.fill"
        } else if lease.actual == true && !lease.owned {
            d.title = "기존 덮개 설정 유지"; d.detail = "외부 설정은 이 앱에서 해제하지 않음"
            d.symbol = "exclamationmark.triangle"; d.warning = true
        } else if active && lease.actual == true && wantsLid {
            d.title = "덮개 닫아도 유지"; d.detail = "시스템 설정 확인됨"; d.symbol = "sunrise.fill"
        } else if active {
            d.title = wantsLid ? "덮개 유지 확인 필요" : "덮개 열림만 유지"
            d.detail = wantsLid ? "권한과 잠자기 설정을 확인하세요" :
                (lidMode && lidOnlyOnAC ? "충전기를 연결해야 덮개 유지" : "덮개를 닫으면 잠들 수 있음")
            d.symbol = wantsLid ? "exclamationmark.triangle.fill" : "sun.max.fill"
            d.warning = true
        } else if lease.actual == nil {
            d.title = "깨어있기 꺼짐"; d.detail = "시스템 설정 확인 불가"
            d.symbol = "exclamationmark.triangle"; d.warning = true
        }
        return d
    }

    @objc private func togglePanel() {
        if popover.isShown { popover.performClose(nil); return }
        guard let anchor = anchorView else { return }
        lease.refresh()
        sampleUsage()
        updateIcon()
        if travel { readOtherAssertions() }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    private var anchorView: NSView? {
        if notchPanel?.isVisible == true, let notchView { return notchView }
        return statusItem?.button
    }
    private func presentMenu(_ menu: NSMenu) {
        popover.performClose(nil)
        guard let view = anchorView else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: view)
    }
    private func confirm(_ title: String, _ text: String, _ action: String) -> Bool {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let prompt = NSAlert()
        prompt.messageText = title
        prompt.informativeText = text
        prompt.addButton(withTitle: "취소")
        prompt.addButton(withTitle: action)
        return prompt.runModal() == .alertSecondButtonReturn
    }

    private func allowChange() -> Bool {
        jobs.isEmpty || confirm("연결한 작업이 남아 있습니다", "작업 연결을 해제하면 실행 중에 맥이 잠들 수 있습니다. 작업 자체는 종료하지 않습니다.", "연결 해제 후 변경")
    }

    private func readOtherAssertions() {
        guard !queryingOthers else { return }
        queryingOthers = true
        let myPID = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .utility).async {
            let text = runOutput(pmsetPath, ["-g", "assertions"])
            let count = Set(text.split(separator: "\n").compactMap { row -> Int32? in
                guard row.contains("pid "), !row.contains("(powerd)"),
                      row.contains("PreventUserIdleSystemSleep") || row.contains("PreventSystemSleep") ||
                      row.contains("NoIdleSleepAssertion") || row.contains("PreventUserIdleDisplaySleep"),
                      let range = row.range(of: "pid "),
                      let id = Int32(row[range.upperBound...].prefix(while: { $0.isNumber })), id != myPID else { return nil }
                return id
            }).count
            DispatchQueue.main.async {
                self.queryingOthers = false
                guard self.travel else { return }
                let other = Power.sleepDisabled()
                if other == true { self.others = "다른 잠자기 방지 설정이 켜져 있습니다." }
                else if text.isEmpty || other == nil { self.others = "다른 앱의 잠자기 방지 상태를 확인할 수 없습니다." }
                else if count > 0 { self.others = "다른 프로세스 \(count)개가 잠자기 또는 화면 꺼짐을 막고 있습니다." }
                else { self.others = "다른 앱의 잠자기 방지 요청이 감지되지 않았습니다." }
                self.updateIcon()
            }
        }
    }

    private func switchTravel() {
        if travel {
            travel = false
            cancelSleep()
            suppressAuto = false
            others = ""
            usage.record("이동 모드 해제")
            evaluateAuto()
        } else {
            guard confirm("이동 모드를 시작할까요?", "이 앱의 잠자기 방지를 해제하고 자동 켜기를 멈춥니다. 맥이 잠들면 실행 중인 작업이 일시 중지될 수 있습니다. 다른 앱의 요청은 그대로 둡니다.", "이동 모드 시작") else { return }
            travel = true
            stopSession()
            usage.record("이동 모드 시작")
            others = "다른 앱의 잠자기 방지 요청을 확인하는 중입니다."
            readOtherAssertions()
            if !popover.isShown { togglePanel() }
        }
    }

    private func handle(_ a: String) {
        defer { updateIcon() }
        if a == "settings" { presentMenu(menu); return }
        if a == "recover" { syncLid(force: true); return }
        if a == "power" && active && lease.restoring {
            if allowChange() { deactivate() }
            return
        }
        if a == "travel" { switchTravel(); return }
        guard !travel && !lease.restoring else { if !popover.isShown { togglePanel() }; return }
        switch a {
        case "power":
            if active { if allowChange() { deactivate() } } else { activate() }
        case "jobs": chooseJobs()
        case "display": toggleDisplay()
        case "smart": toggleSmart()
        case "hotkeys": toggleKeys()
        case "more":
            let more = NSMenu()
            for m in [15,30,60,120,240,480] {
                more.addItem(item(m < 60 ? "\(m)분" : "\(m/60)시간", #selector(pickTime(_:)), tag: m))
            }
            presentMenu(more)
        default:
            if a.hasPrefix("time:"), let m = Int(a.dropFirst(5)), [0,15,30,60,120,240,480].contains(m), allowChange() {
                activate(minutes: m == 0 ? nil : m)
            } else if a.hasPrefix("extend:"), let m = Int(a.dropFirst(7)) {
                guard let end = SessionPolicy.extended(endDate, minutes: m) else {
                    if !popover.isShown { togglePanel() }
                    return
                }
                endDate = end
                replyID = nil
                warnedTimer = false
                usage.record("타이머 \(m)분 연장")
            } else if a.hasPrefix("profile:") { selectProfile(String(a.dropFirst(8))) }
        }
    }
    @objc private func pickTime(_ sender: NSMenuItem) { handle("time:\(sender.tag)") }

    private func chooseJobs() {
        popover.performClose(nil)
        let list = WorkMonitor.candidates()
        let choices = jobs + list.filter { !jobs.contains($0) }
        guard !choices.isEmpty else { alert("연결 가능한 작업 없음", "작업을 시작한 뒤 다시 시도하세요."); return }
        let picker = JobPicker(choices: choices, selection: jobs)
        guard let chosen = picker.choose() else { return }
        let running = chosen.filter { WorkMonitor.isRunning($0) }
        guard !running.isEmpty else {
            alert("실행 중인 작업을 선택하세요", "이전에 선택한 유지 방식은 그대로 둡니다."); return
        }
        if activate(linked: running), !popover.isShown { togglePanel() }
    }
    private func selectProfile(_ name: String) {
        guard let value = profile(name), confirm("\(name) 프로필 적용", value.summary +
            "\n배터리와 발열 보호 설정은 그대로 둡니다. 기존 타이머와 연결한 작업은 유지합니다." +
            (autoStarted && (!value.auto || smart != value.smart) ?
                "\n진행 중인 자동 세션은 직접 끌 때까지 유지합니다. 새 감지 방식은 다음 세션부터 적용합니다." : "") +
            (name == "외출" ? "\n이동 전에는 별도로 이동 모드를 켜세요." : ""), "적용") else { return }
        let old = currentProfile
        keepDisplay = value.display
        if active && !applyAssertion() {
            keepDisplay = old.display; alert("프로필 변경 실패", "기존 잠자기 방지를 유지합니다."); return
        }
        lidMode = value.lid
        lidOnlyOnAC = value.onlyAC
        autoMode = value.auto
        smart = value.smart
        defaults.set(name, forKey: "lastProfile")
        if active && autoStarted && (!autoMode || smart != old.smart) { autoStarted = false; autoReasons = [] }
        usage.record("\(name) 프로필 적용")
        syncLid(force: true)
        periodicCheck()
    }
    @objc private func saveProfile(_ sender: NSMenuItem) {
        guard AwakeProfile.names.indices.contains(sender.tag) else { return }
        let name = AwakeProfile.names[sender.tag]
        guard confirm("\(name) 프로필에 저장", currentProfile.summary + "\n이 프로필의 이전 설정을 바꿉니다.", "저장"),
              let data = try? JSONEncoder().encode(currentProfile) else { return }
        defaults.set(data, forKey: "profile." + name)
        defaults.set(name, forKey: "lastProfile")
        usage.record("\(name) 프로필 저장")
        updateIcon()
    }
    @objc private func returnToAuto() {
        guard active && !autoStarted && autoMode && !travel && !lease.restoring else { return }
        guard confirm("자동 감지에 맡길까요?", "타이머나 작업 연결을 해제합니다. 감지 대상이 없으면 잠자기 방지가 바로 꺼질 수 있습니다.", "자동으로 전환") else { return }
        guard active && cutoff == nil && !travel else { periodicCheck(); return }
        jobs = []
        replyID = nil
        endDate = nil
        autoStarted = true
        suppressAuto = false
        usage.record("자동 감지로 전환")
        evaluateAuto()
        updateIcon()
    }
    @objc private func toggleSmart() {
        if !smart {
            guard confirm("스마트 자동 감지 켜기", "Claude·Codex·Gemini의 CPU 활동으로 작업 여부를 추정합니다. 원격 응답을 기다릴 때는 놓칠 수 있으므로 중요한 작업은 직접 연결하세요. 현재 자동 세션은 끌 때까지 유지합니다.", "켜기") else { return }
            if autoStarted { autoStarted = false; autoReasons = [] }
        }
        smart.toggle()
        if smart { autoMode = true }
        evaluateAuto()
        updateIcon()
    }
    @objc private func toggleKeys() {
        let enabled = defaults.bool(forKey: "hotkeys")
        if enabled { shortcuts.stop(); defaults.set(false, forKey: "hotkeys") }
        else { registerKeys(silent: false) }
        updateIcon()
    }
    private func registerKeys(silent: Bool) {
        let ok = shortcuts.start { [weak self] action in
            DispatchQueue.main.async { self?.handle(action) }
        }
        defaults.set(ok, forKey: "hotkeys")
        if !ok {
            usage.record("단축키 등록 충돌")
            if !silent { alert("단축키 등록 실패", "다른 앱과 충돌하는 단축키가 있어 두 단축키 모두 등록하지 않았습니다.") }
        }
    }
    @objc private func clearHistory() {
        if confirm("최근 기록과 오늘의 집계 지우기", "이 맥에 저장한 깨어있기 사용 기록과 오늘의 합계가 지워집니다.", "지우기") {
            usage.clear(); sampleUsage(); updateIcon()
        }
    }

    private func item(_ title: String, _ action: Selector?, tag: Int = 0, on: Bool = false, indent: Int = 0) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.tag = tag
        i.state = on ? .on : .off
        i.indentationLevel = indent
        return i
    }

    private func note(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        menu.addItem(note(panel.data.title + " · " + panel.data.detail))
        if active && !autoStarted && autoMode && !travel {
            menu.addItem(item("지금부터 자동 감지에 맡기기…", #selector(returnToAuto)))
        }
        let profiles = NSMenuItem(title: "현재 설정을 프로필에 저장", action: nil, keyEquivalent: "")
        let saves = NSMenu()
        for (i,name) in AwakeProfile.names.enumerated() {
            saves.addItem(item(name + "…", #selector(saveProfile(_:)), tag: i))
        }
        profiles.submenu = saves
        menu.addItem(profiles)
        menu.addItem(item("스마트 자동 감지", #selector(toggleSmart), on: smart))
        menu.addItem(item("전역 단축키", #selector(toggleKeys), on: defaults.bool(forKey: "hotkeys")))
        menu.addItem(note("⌃⌥⌘K 켜기·끄기  /  ⌃⌥⌘E 30분 연장"))
        menu.addItem(.separator())
        menu.addItem(item("덮개 닫아도 계속 실행", #selector(toggleLid), on: lidMode))
        let ac = item("충전기 연결 중에만 (분리 시 덮개 유지 해제)", #selector(toggleLidOnlyOnAC), on: lidOnlyOnAC, indent: 1)
        ac.isEnabled = lidMode
        menu.addItem(ac)
        menu.addItem(item("화면도 켜 두기", #selector(toggleDisplay), on: keepDisplay))
        menu.addItem(item("배터리 \(batteryLimit)% 미만이면 자동으로 끄기", #selector(toggleBattery), on: batteryGuard))
        menu.addItem(item("맥이 뜨거워지면 자동으로 끄기", #selector(toggleHeat), on: heatGuard))
        menu.addItem(item("메뉴 막대에 남은 시간 표시", #selector(toggleShowTime), on: showTime))

        // 알림
        let alertItem = NSMenuItem(title: "알림", action: nil, keyEquivalent: "")
        let alertMenu = NSMenu()
        alertMenu.addItem(item("전체 알림", #selector(toggleWarn), on: warnEnabled))
        alertMenu.addItem(item("맥에서 경고음·음성", #selector(toggleSound), on: soundEnabled))
        alertMenu.addItem(.separator())
        alertMenu.addItem(item(Alerts.validTopic(ntfyTopic) ? "휴대폰 알림(ntfy): 설정됨 — 바꾸기…" : "휴대폰 알림(ntfy) 설정…",
                               #selector(setupNtfy)))
        alertMenu.addItem(item("시험 알림 보내기", #selector(testAlert)))
        alertMenu.addItem(.separator())
        addNoticePreferences(to: alertMenu)
        alertItem.submenu = alertMenu
        menu.addItem(alertItem)
        menu.addItem(.separator())

        // 자동 켜기
        let autoItem = NSMenuItem(title: "자동 켜기", action: nil, keyEquivalent: "")
        let autoMenu = NSMenu()
        autoMenu.addItem(item("아래 앱이 실행 중이면 자동으로 켜기", #selector(toggleAutoMode), on: autoMode))
        autoMenu.addItem(.separator())
        let list = triggers
        for (i, t) in list.enumerated() {
            let ti = item(t.name, #selector(toggleTrigger(_:)), tag: i, on: t.enabled)
            ti.isEnabled = autoMode
            autoMenu.addItem(ti)
        }
        autoMenu.addItem(.separator())
        autoMenu.addItem(item("앱 추가…", #selector(addTriggerApp)))
        let custom = list.enumerated().filter { !$0.element.builtIn }
        if !custom.isEmpty {
            let rmItem = NSMenuItem(title: "목록에서 빼기", action: nil, keyEquivalent: "")
            let rmMenu = NSMenu()
            for (i, t) in custom { rmMenu.addItem(item(t.name, #selector(removeTrigger(_:)), tag: i)) }
            rmItem.submenu = rmMenu
            autoMenu.addItem(rmItem)
        }
        autoMenu.addItem(.separator())
        autoMenu.addItem(note("대상이 모두 끝나면 자동으로 꺼집니다"))
        autoMenu.addItem(note("손으로 끄면 대상이 끝날 때까지 다시 켜지 않습니다"))
        autoItem.submenu = autoMenu
        menu.addItem(autoItem)

        // 위치
        let posItem = NSMenuItem(title: "위치", action: nil, keyEquivalent: "")
        let posMenu = NSMenu()
        posMenu.addItem(item("오른쪽", #selector(setPlacement(_:)), tag: 0, on: placement == .right))
        posMenu.addItem(item("노치 왼쪽", #selector(setPlacement(_:)), tag: 1, on: placement == .notchLeft))
        posMenu.addItem(.separator())
        posMenu.addItem(note("⌘ 누른 채 끌어서도 옮길 수 있습니다"))
        posItem.submenu = posMenu
        menu.addItem(posItem)

        menu.addItem(item("최근 기록과 오늘의 집계 지우기…", #selector(clearHistory)))
        menu.addItem(item("로그인 시 자동 실행", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        menu.addItem(.separator())

        if Power.hasPermission() {
            menu.addItem(item("관리자 권한 해제…", #selector(removePermission)))
        } else {
            menu.addItem(item("관리자 권한 등록… (덮개 닫힘 유지에 필요)", #selector(addPermission)))
        }
        menu.addItem(item("깨어있기 종료", #selector(quitApp)))
    }

    // MARK: 메뉴 동작

    @objc private func quitApp() {
        guard allowChange() else { return }
        NSApp.terminate(nil)
    }

    @objc private func toggleLid() {
        lidMode.toggle()
        if lidMode && active && !Power.hasPermission() && !offerPermission(first: false) { lidMode = false }
        syncLid(force: true)
        updateIcon()
    }

    @objc private func toggleLidOnlyOnAC() {
        lidOnlyOnAC.toggle()
        syncLid(force: true)
        updateIcon()
    }

    @objc private func toggleDisplay() {
        keepDisplay.toggle()
        if active && !applyAssertion() { keepDisplay.toggle(); alert("화면 설정 변경 실패", "기존 잠자기 방지는 그대로 유지합니다.") }
        updateIcon()
    }

    @objc private func toggleBattery() { batteryGuard.toggle(); periodicCheck() }
    @objc private func toggleHeat() { heatGuard.toggle(); periodicCheck() }

    @objc private func toggleWarn() { warnEnabled.toggle(); replyID = nil }
    @objc private func toggleSound() { soundEnabled.toggle() }

    @objc private func setupNtfy() {
        NSApp.activate(ignoringOtherApps: true)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = Alerts.validTopic(ntfyTopic) ? ntfyTopic : Alerts.randomTopic()
        field.isEditable = true
        let a = NSAlert()
        a.messageText = "휴대폰 알림(ntfy) 설정"
        a.informativeText = """
        1. 휴대폰에 ntfy 앱을 설치합니다(무료).
        2. 앱에서 + 를 눌러 아래 주제 이름을 그대로 구독합니다.
        3. 저장한 뒤 '시험 알림 보내기'로 확인합니다.

        주제 이름을 아는 사람은 누구나 이 알림을 볼 수 있으니 무작위 이름을 그대로 쓰세요.
        알림 문구는 ntfy.sh 서버를 거쳐 전달됩니다. 비우고 저장하면 휴대폰 알림을 끕니다.
        """
        a.accessoryView = field
        a.addButton(withTitle: "저장하고 복사")
        a.addButton(withTitle: "취소")
        a.addButton(withTitle: "새 무작위 이름")
        while true {
            let r = a.runModal()
            if r == .alertThirdButtonReturn { field.stringValue = Alerts.randomTopic(); continue }
            guard r == .alertFirstButtonReturn else { return }
            let t = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { ntfyTopic = ""; return }
            guard Alerts.validTopic(t) else {
                alert("주제 이름을 확인해 주세요", "영문·숫자·-·_ 로 8~64자여야 합니다.")
                continue
            }
            ntfyTopic = t
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(t, forType: .string)
            return
        }
    }

    @objc private func testAlert() {
        let hasTopic = Alerts.validTopic(ntfyTopic)
        if soundEnabled { Alerts.speak("깨어있기 시험 알림입니다") }
        guard hasTopic else {
            if !soundEnabled { alert("알림 방법이 꺼져 있습니다", "경고음을 켜거나 휴대폰 알림(ntfy)을 설정해 주세요.") }
            return
        }
        Alerts.push(topic: ntfyTopic, title: "깨어있기 시험 알림",
                    message: "이 알림이 보이면 휴대폰 알림이 잘 설정된 것입니다.", priority: 3) { [weak self] ok in
            if !ok { self?.alert("휴대폰 알림을 보내지 못했습니다", "인터넷 연결과 주제 이름을 확인해 주세요.") }
        }
    }

    @objc private func toggleShowTime() {
        showTime.toggle()
        updateIcon()
    }

    @objc private func toggleAutoMode() {
        autoMode.toggle()
        if !autoMode && active && autoStarted {
            autoStarted = false
            autoReasons = []
            usage.record("자동 켜기 중단 · 현재 유지 계속")
        }
        evaluateAuto()
        updateIcon()
    }

    @objc private func toggleTrigger(_ sender: NSMenuItem) {
        var list = triggers
        guard list.indices.contains(sender.tag) else { return }
        list[sender.tag].enabled.toggle()
        triggers = list
        evaluateAuto()
    }

    @objc private func addTriggerApp() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "자동 켜기에 넣을 앱 선택"
        panel.prompt = "추가"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        var list = triggers
        var skipped: [String] = []
        for url in panel.urls {
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            guard let id = Bundle(url: url)?.bundleIdentifier else { skipped.append(name); continue }
            if list.contains(where: { $0.bundleIDs.contains(id) }) { continue }
            list.append(Trigger(id: "app:\(id)", name: name, bundleIDs: [id]))
        }
        triggers = list
        if !skipped.isEmpty { alert("추가하지 못한 앱", "앱 식별자를 읽을 수 없습니다: \(skipped.joined(separator: ", "))") }
        evaluateAuto()
    }

    @objc private func removeTrigger(_ sender: NSMenuItem) {
        var list = triggers
        guard list.indices.contains(sender.tag), !list[sender.tag].builtIn else { return }
        list.remove(at: sender.tag)
        triggers = list
        evaluateAuto()
    }

    @objc private func setPlacement(_ sender: NSMenuItem) {
        placement = sender.tag == 1 ? .notchLeft : .right
        applyPlacement()
        if placement == .notchLeft && NotchGeo.notchScreen() == nil {
            alert("노치가 있는 화면이 없습니다", "노치가 있는 화면에서만 노치 왼쪽에 표시됩니다. 지금은 오른쪽에 둡니다.")
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            alert("로그인 항목을 바꾸지 못했습니다",
                  "시스템 설정 → 일반 → 로그인 항목에서 직접 추가해 주세요.\n(\(error.localizedDescription))")
        }
    }

    @objc private func addPermission() {
        if offerPermission(first: false) { syncLid(force: true); updateIcon() }
    }
    @objc private func removePermission() {
        guard !lease.owned && !lease.restoring && !wantsLid else {
            alert("덮개 유지부터 꺼 주세요", "현재 설정을 복구한 뒤 권한을 해제할 수 있습니다.")
            return
        }
        if !Permission.uninstall() { alert("해제하지 못했습니다", "비밀번호 창을 취소했거나 오류가 났습니다.") }
        updateIcon()
    }
}

MainActor.assumeIsolated {
    // 새 인스턴스가 다른 세션의 전원 설정을 덮어쓰지 않는다.
    if let id = Bundle.main.bundleIdentifier,
       NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
           $0.processIdentifier != getpid() && !$0.isTerminated
       }) { exit(0) }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
