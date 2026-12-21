// 깨어있기 (LidAwake) — 메뉴 막대에서 켜고 끄는 잠자기 방지 앱
// - 일반 잠자기 방지: IOPMAssertion (관리자 권한 불필요)
// - 덮개 닫아도 계속 실행: pmset disablesleep (처음 한 번 등록한 sudoers 규칙으로 실행)
// - 시간 제한, 배터리 부족·발열 자동 해제, 해제 시 덮개가 닫혀 있으면 바로 잠자기
// - 충전 중에만 덮개 유지(선택), 앱·다운로드 감지 시 자동 켜기, 남은 시간 표시
// - 위치: 메뉴 막대 오른쪽 또는 노치 왼쪽

import Cocoa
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

    static func isSleepDisabled() -> Bool { rootDomainBool("SleepDisabled") ?? false }
    static func isLidClosed() -> Bool { rootDomainBool("AppleClamshellState") ?? false }

    static func hasExternalDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return false }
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
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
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
        runAsAdmin("\(pmsetPath) -a disablesleep 0; /bin/rm -f \(sudoersPath)",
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
                     done: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard validTopic(topic), let url = URL(string: ntfyServer) else {
            if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done(false) } } }
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["topic": topic, "title": title, "message": message,
                                   "priority": priority, "tags": ["sunny"]]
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
        var names = Set<String>()
        for line in runOutput("/bin/ps", ["-axo", "comm="]).split(separator: "\n") {
            names.insert((String(line) as NSString).lastPathComponent.lowercased())
        }
        let runners: Set<String> = ["node", "bun", "deno"]
        for line in runOutput("/bin/ps", ["-axww", "-o", "args="]).split(separator: "\n") {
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
        let needProcs = enabled.contains { !$0.processNames.isEmpty }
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
    var active = false { didSet { needsDisplay = true } }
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
        guard let sym = NSImage(systemSymbolName: active ? "sun.max.fill" : "moon.zzz", accessibilityDescription: nil)?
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
    private var lidApplied = false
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
        set { defaults.set(newValue, forKey: "ntfyTopic") }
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

        // 이전에 비정상 종료돼 덮개 잠자기가 꺼진 채 남아 있으면 되돌린다
        if Power.isSleepDisabled() && Power.hasPermission() { _ = Power.setLidSleepDisabled(false) }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "LidAwake"  // ⌘ 드래그로 옮긴 오른쪽 순서를 macOS가 기억
        statusItem.button?.imagePosition = .imageLeading
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        rebuildMenu()
        applyPlacement()
        observeChanges()
        Power.watchPowerSource()

        tick = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.periodicCheck() }
        }

        if !Power.hasPermission() && !defaults.bool(forKey: "askedPermission") {
            defaults.set(true, forKey: "askedPermission")
            DispatchQueue.main.async { self.offerPermission(first: true) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.evaluateAuto() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopSession()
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
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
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

    // MARK: 켜기/끄기

    /// 켜기. 이미 켜져 있으면 시간·방식만 바꾼다
    private func activate(hours: Int?, auto: Bool = false) {
        if !auto && lidMode && !Power.hasPermission() {
            if !offerPermission(first: false) {
                lidMode = false
                alert("덮개 닫힘 유지 없이 켭니다",
                      "관리자 권한이 등록되지 않아 '화면이 켜져 있는 동안 잠자기 방지'만 적용합니다. 덮개를 닫으면 잠듭니다.")
            }
        }
        if !hasAssertion { applyAssertion() }
        endDate = hours.map { Date().addingTimeInterval(Double($0) * 3600) }
        autoStarted = auto
        if !auto { suppressAuto = false }
        active = true
        syncLid()
        updateIcon()
    }

    private func applyAssertion() {
        if hasAssertion { IOPMAssertionRelease(assertionID); hasAssertion = false }
        let type = keepDisplay ? "PreventUserIdleDisplaySleep" : "PreventUserIdleSystemSleep"
        hasAssertion = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                   "LidAwake" as CFString, &assertionID) == kIOReturnSuccess
    }

    /// 덮개 닫힘 유지를 지금 상황(켜짐·설정·충전기)에 맞춘다
    private func syncLid() {
        let want = active && lidMode && (!lidOnlyOnAC || Power.onAC())
        if want && !lidApplied {
            if Power.hasPermission() { lidApplied = Power.setLidSleepDisabled(true) }
        } else if !want && lidApplied {
            _ = Power.setLidSleepDisabled(false)
            lidApplied = false
            // 덮개를 닫은 채 유지가 풀렸으면(외부 모니터 없을 때) 바로 잠재운다
            if Power.isLidClosed() && !Power.hasExternalDisplay() { Power.sleepNow() }
        }
    }

    /// 실제 해제 (설정 되돌리기)
    private func stopSession() {
        if hasAssertion { IOPMAssertionRelease(assertionID); hasAssertion = false }
        if lidApplied { _ = Power.setLidSleepDisabled(false); lidApplied = false }
        active = false
        autoStarted = false
        endDate = nil
        autoReasons = []
    }

    /// 끄기. reason이 있으면 앱이 스스로 끈 것(시간·배터리·발열·대상 종료)
    private func deactivate(reason: String? = nil) {
        guard active else { return }
        stopSession()
        // 자동 켜기 대상이 아직 있으면, 사라질 때까지 다시 켜지 않는다
        if autoMode && !lastHits.isEmpty { suppressAuto = true }
        if let reason {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            lastAutoOff = "\(reason) (\(f.string(from: Date())))"
            let sleepAfter = Power.isLidClosed() && !Power.hasExternalDisplay()
            // 배터리·발열로 꺼지면 알린다. 덮개를 닫은 채면 알림이 나간 뒤(최대 8초) 잠재운다
            if warnEnabled && (reason.hasPrefix("배터리") || reason == "발열") {
                let msg = "\(reason) 때문에 깨어있기를 껐습니다." + (sleepAfter ? " 덮개가 닫혀 있어 맥을 잠재웁니다." : "")
                notify(title: "깨어있기 꺼짐", message: msg, speech: "\(reason) 때문에 깨어있기를 껐습니다", priority: 5) {
                    if sleepAfter { Power.sleepNow() }
                }
            } else if sleepAfter {
                Power.sleepNow()
            }
        }
        updateIcon()
    }

    /// 경고음·음성과 휴대폰 푸시. after는 푸시가 끝난 뒤(또는 푸시를 안 쓰면 바로) 불린다
    private func notify(title: String, message: String, speech: String, priority: Int = 4,
                        after: (@MainActor () -> Void)? = nil) {
        if soundEnabled { Alerts.speak(speech) }
        let topic = ntfyTopic
        guard Alerts.validTopic(topic) else { after?(); return }
        // 음성이 끝날 시간을 조금 둔 뒤 잠재운다
        Alerts.push(topic: topic, title: title, message: message, priority: priority) { _ in
            if let after { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { after() } } }
        }
    }

    /// 꺼지기 전 미리 알림 (배터리 25%, 발열 '따뜻함')
    private func checkWarnings() {
        guard active, warnEnabled else { return }
        if let b = Power.battery(), batteryGuard {
            if b.onAC || b.percent > warnLevel { warnedBattery = false }
            else if !warnedBattery && b.percent >= batteryLimit {
                warnedBattery = true
                notify(title: "깨어있기: 배터리 \(b.percent)%",
                       message: "배터리가 \(batteryLimit)% 아래로 내려가면 깨어있기가 꺼지고, 덮개가 닫혀 있으면 맥이 잠듭니다. 충전기를 연결하면 계속 켜져 있습니다.",
                       speech: "배터리 \(b.percent)퍼센트. 곧 깨어있기가 꺼집니다")
            }
        }
        if heatGuard {
            let s = ProcessInfo.processInfo.thermalState
            if s == .nominal { warnedHeat = false }
            else if s == .fair && !warnedHeat {
                warnedHeat = true
                notify(title: "깨어있기: 맥이 따뜻해지는 중",
                       message: "더 뜨거워지면 깨어있기가 꺼지고, 덮개가 닫혀 있으면 맥이 잠듭니다. 가방 속이라면 꺼내 두세요.",
                       speech: "맥이 따뜻해지고 있습니다. 더 뜨거워지면 깨어있기가 꺼집니다")
            }
        }
    }

    private func powerSourceChanged() {
        guard active else { return }
        syncLid()
        periodicCheck()
    }

    private func periodicCheck() {
        if active {
            if let end = endDate, Date() >= end { deactivate(reason: "시간 종료"); return }
            if batteryGuard && Power.batteryLow() { deactivate(reason: "배터리 \(batteryLimit)% 미만"); return }
            if heatGuard && Power.isHot() { deactivate(reason: "발열"); return }
            checkWarnings()
        }
        evaluateAuto()
        updateIcon()
        applyPlacement()
    }

    /// 앱·다운로드 감지는 백그라운드에서 하고, 결과로 켜고 끄는 것은 메인에서 한다
    private let detectQueue = DispatchQueue(label: "lidawake.detect")
    private var detecting = false
    /// 마지막 감지 결과 (손으로 끌 때 다시 켜지 않을지 판단)
    private var lastHits: [String] = []

    /// 다운로드 폴더 확인은 따로 돈다: 첫 접근 때 macOS 허용 창이 뜨면 대답할 때까지 멈추므로
    /// 앱 감지까지 같이 멈추지 않게 한다. 결과가 바뀌면 다시 평가한다
    private let downloadQueue = DispatchQueue(label: "lidawake.downloads")
    private var checkingDownloads = false
    private var downloadHit = false

    private func evaluateAuto() {
        guard autoMode else { applyAuto([]); return }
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
        guard !detecting else { return }
        detecting = true
        let apps = Detect.appSnapshot()
        detectQueue.async {
            var hits = Detect.matching(list, apps: apps)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.detecting = false
                    if wantDownloads && self.downloadHit { hits.append("다운로드") }
                    self.applyAuto(self.autoMode ? hits : [])
                }
            }
        }
    }

    /// 앱·다운로드 감지 결과에 따라 자동으로 켜고 끈다
    private func applyAuto(_ hits: [String]) {
        lastHits = hits
        if hits.isEmpty {
            suppressAuto = false
            if active && autoStarted { deactivate(reason: "자동 켜기 대상 종료") }
            return
        }
        if active {
            if autoStarted { autoReasons = hits }
            return
        }
        guard !suppressAuto,
              !(batteryGuard && Power.batteryLow()),
              !(heatGuard && Power.isHot()) else { return }
        activate(hours: nil, auto: true)
        autoReasons = hits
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
        rebuildMenu()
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
        let name = active ? "sun.max.fill" : "moon.zzz"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: active ? "깨어있기 켜짐" : "깨어있기 꺼짐")
        img?.isTemplate = true
        let tip = active ? "깨어있기: 켜짐" : "깨어있기: 꺼짐"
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
            v.active = active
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
        v.active = active
        v.timeText = timeText
        v.onClick = { [weak self] in self?.popUpFromPanel() }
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

    private func popUpFromPanel() {
        guard let v = notchView else { return }
        v.highlighted = true
        rebuildMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: v)
        v.highlighted = false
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

    private func statusText() -> String {
        guard active else { return "꺼짐 — 평소대로 잠듭니다" }
        var s = "켜짐"
        if let end = endDate { s += " · 남은 시간 \(timeLabel(end))" } else { s += " · 끌 때까지" }
        if lidApplied { s += " · 덮개 닫아도 유지" }
        else if lidMode && lidOnlyOnAC && !Power.onAC() { s += " · 배터리라 덮개 닫으면 잠듦" }
        else { s += " · 덮개 닫으면 잠듦" }
        return s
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
        menu.addItem(note(statusText()))
        if active && autoStarted && !autoReasons.isEmpty {
            menu.addItem(note("자동으로 켜짐: \(autoReasons.joined(separator: ", ")) 실행 중"))
        } else if suppressAuto && autoMode {
            menu.addItem(note("자동 켜기 잠시 멈춤 (대상이 모두 끝나면 다시 동작)"))
        }
        if let off = lastAutoOff { menu.addItem(note("마지막 자동 끄기: \(off)")) }
        menu.addItem(.separator())

        menu.addItem(item("켜기 (끌 때까지)", #selector(startTimed(_:)), tag: 0, on: active && endDate == nil))
        for h in [1, 2, 4, 8] {
            menu.addItem(item("\(h)시간 켜기", #selector(startTimed(_:)), tag: h))
        }
        let off = item("끄기", #selector(stop))
        off.isEnabled = active
        menu.addItem(off)
        menu.addItem(.separator())

        menu.addItem(item("덮개 닫아도 계속 실행", #selector(toggleLid), on: lidMode))
        let ac = item("충전기 연결 중에만", #selector(toggleLidOnlyOnAC), on: lidOnlyOnAC, indent: 1)
        ac.isEnabled = lidMode
        menu.addItem(ac)
        menu.addItem(item("화면도 켜 두기", #selector(toggleDisplay), on: keepDisplay))
        menu.addItem(item("배터리 \(batteryLimit)% 미만이면 자동으로 끄기", #selector(toggleBattery), on: batteryGuard))
        menu.addItem(item("맥이 뜨거워지면 자동으로 끄기", #selector(toggleHeat), on: heatGuard))
        menu.addItem(item("메뉴 막대에 남은 시간 표시", #selector(toggleShowTime), on: showTime))

        // 알림
        let alertItem = NSMenuItem(title: "알림", action: nil, keyEquivalent: "")
        let alertMenu = NSMenu()
        alertMenu.addItem(item("꺼지기 전에 알리기 (배터리 \(warnLevel)%·발열)", #selector(toggleWarn), on: warnEnabled))
        alertMenu.addItem(item("맥에서 경고음·음성", #selector(toggleSound), on: soundEnabled))
        alertMenu.addItem(.separator())
        alertMenu.addItem(item(Alerts.validTopic(ntfyTopic) ? "휴대폰 알림(ntfy): 설정됨 — 바꾸기…" : "휴대폰 알림(ntfy) 설정…",
                               #selector(setupNtfy)))
        alertMenu.addItem(item("시험 알림 보내기", #selector(testAlert)))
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

        menu.addItem(item("로그인 시 자동 실행", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        menu.addItem(.separator())

        if Power.hasPermission() {
            menu.addItem(item("관리자 권한 해제…", #selector(removePermission)))
        } else {
            menu.addItem(item("관리자 권한 등록… (덮개 닫힘 유지에 필요)", #selector(addPermission)))
        }
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // MARK: 메뉴 동작

    @objc private func startTimed(_ sender: NSMenuItem) { activate(hours: sender.tag == 0 ? nil : sender.tag) }
    @objc private func stop() { deactivate() }

    @objc private func toggleLid() {
        lidMode.toggle()
        if lidMode && active && !Power.hasPermission() && !offerPermission(first: false) { lidMode = false }
        syncLid()
    }

    @objc private func toggleLidOnlyOnAC() {
        lidOnlyOnAC.toggle()
        syncLid()
    }

    @objc private func toggleDisplay() {
        keepDisplay.toggle()
        if active { applyAssertion() }
    }

    @objc private func toggleBattery() { batteryGuard.toggle() }
    @objc private func toggleHeat() { heatGuard.toggle() }

    @objc private func toggleWarn() { warnEnabled.toggle() }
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
        evaluateAuto()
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

    @objc private func addPermission() { offerPermission(first: false) }

    @objc private func removePermission() {
        if lidApplied { _ = Power.setLidSleepDisabled(false); lidApplied = false }
        if !Permission.uninstall() { alert("해제하지 못했습니다", "비밀번호 창을 취소했거나 오류가 났습니다.") }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
