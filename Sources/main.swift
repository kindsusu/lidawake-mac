// 깨어있기 (LidAwake) — 메뉴 막대에서 켜고 끄는 잠자기 방지 앱
// - 일반 잠자기 방지: IOPMAssertion (관리자 권한 불필요)
// - 덮개 닫아도 계속 실행: pmset disablesleep (처음 한 번 등록한 sudoers 규칙으로 실행)
// - 시간 제한, 배터리 부족 자동 해제, 해제 시 덮개가 닫혀 있으면 바로 잠자기

import Cocoa
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement

let sudoersPath = "/etc/sudoers.d/lidawake"
let pmsetPath = "/usr/bin/pmset"
let batteryLimit = 20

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

    static func sleepNow() { runCommand(pmsetPath, ["sleepnow"]) }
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

// MARK: - 위치: 메뉴 막대 오른쪽(기본) 또는 노치 왼쪽
// 노치 왼쪽은 NSStatusItem이 갈 수 없어 메뉴 막대 위에 작은 패널(창 레벨 statusBar)로 그린다.
// 사용량 위젯(usage-widgets-mac)이 노치 왼쪽에 있으면 그 왼쪽에 붙어 겹치지 않는다.

enum Placement: String { case right, notchLeft }

enum NotchGeo {
    static let gap: CGFloat = 6
    static let itemWidth: CGFloat = 30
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

    static func panelFrame(_ s: NSScreen) -> NSRect? {
        guard let edge = notchLeftEdge(s) else { return nil }
        let h = menuBarHeight(s)
        return NSRect(x: edge - gap - usageWidgetsOffset() - itemWidth, y: s.frame.maxY - h, width: itemWidth, height: h)
    }
}

/// 노치 왼쪽 패널의 내용: 아이콘을 그리고 클릭·⌘ 드래그를 받는다
final class NotchIconView: NSView {
    var active = false { didSet { needsDisplay = true } }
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
        let rect = NSRect(x: ((bounds.width - sz.width) / 2).rounded(), y: ((bounds.height - sz.height) / 2).rounded(),
                          width: sz.width, height: sz.height)
        let tinted = NSImage(size: sz, flipped: false) { r in
            sym.draw(in: r)
            NSColor.labelColor.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect)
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
    private let defaults = UserDefaults.standard

    private var lidMode: Bool {
        get { defaults.object(forKey: "lidMode") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "lidMode") }
    }
    private var keepDisplay: Bool {
        get { defaults.bool(forKey: "keepDisplay") }
        set { defaults.set(newValue, forKey: "keepDisplay") }
    }
    private var batteryGuard: Bool {
        get { defaults.object(forKey: "batteryGuard") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "batteryGuard") }
    }
    private var placement: Placement {
        get { Placement(rawValue: defaults.string(forKey: "placement") ?? "") ?? .right }
        set { defaults.set(newValue.rawValue, forKey: "placement") }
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
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: NotchGeo.itemWidth, height: 24),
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
        v.active = active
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
        if placement == .notchLeft, let s = NotchGeo.notchScreen(), let frame = NotchGeo.panelFrame(s) {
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

    @objc private func setPlacement(_ sender: NSMenuItem) {
        placement = sender.tag == 1 ? .notchLeft : .right
        applyPlacement()
        if placement == .notchLeft && NotchGeo.notchScreen() == nil {
            alert("노치가 있는 화면이 없습니다", "노치가 있는 화면에서만 노치 왼쪽에 표시됩니다. 지금은 오른쪽에 둡니다.")
        }
    }

    private func observePlacementChanges() {
        DistributedNotificationCenter.default().addObserver(forName: NotchGeo.usageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePlacement() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePlacement() }
        }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedulePlacement() }
            }
        }
        appearanceWatch = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.notchPanel?.appearance = self?.menuBarAppearance } }
        }
    }

    private var termSource: DispatchSourceSignal?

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
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        rebuildMenu()
        applyPlacement()
        observePlacementChanges()

        tick = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.periodicCheck()
                self?.applyPlacement()
            }
        }

        if !Power.hasPermission() && !defaults.bool(forKey: "askedPermission") {
            defaults.set(true, forKey: "askedPermission")
            DispatchQueue.main.async { self.offerPermission(first: true) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        deactivate(auto: false)
    }

    // MARK: 켜기/끄기

    private func activate(hours: Int?) {
        if active { deactivate(auto: false) }
        if lidMode && !Power.hasPermission() {
            if !offerPermission(first: false) {
                lidMode = false
                alert("덮개 닫힘 유지 없이 켭니다",
                      "관리자 권한이 등록되지 않아 '화면이 켜져 있는 동안 잠자기 방지'만 적용합니다. 덮개를 닫으면 잠듭니다.")
            }
        }
        let type = keepDisplay ? "PreventUserIdleDisplaySleep" : "PreventUserIdleSystemSleep"
        hasAssertion = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                   "깨어있기(LidAwake)" as CFString, &assertionID) == kIOReturnSuccess
        if lidMode { lidApplied = Power.setLidSleepDisabled(true) }
        endDate = hours.map { Date().addingTimeInterval(Double($0) * 3600) }
        active = true
        updateIcon()
    }

    /// auto: 시간 만료·배터리 부족처럼 앱이 스스로 끈 경우
    private func deactivate(auto: Bool) {
        if hasAssertion { IOPMAssertionRelease(assertionID); hasAssertion = false }
        if lidApplied { _ = Power.setLidSleepDisabled(false); lidApplied = false }
        let wasActive = active
        active = false
        endDate = nil
        updateIcon()
        // 덮개를 닫은 채 자동으로 꺼졌으면(외부 모니터 없을 때) 바로 잠재운다
        if auto && wasActive && Power.isLidClosed() && !Power.hasExternalDisplay() {
            Power.sleepNow()
        }
    }

    private func periodicCheck() {
        guard active else { return }
        if let end = endDate, Date() >= end { deactivate(auto: true); return }
        if batteryGuard, let b = Power.battery(), !b.onAC, b.percent < batteryLimit {
            deactivate(auto: true)
        }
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

    // MARK: 메뉴

    private func updateIcon() {
        let name = active ? "sun.max.fill" : "moon.zzz"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: active ? "깨어있기 켜짐" : "깨어있기 꺼짐")
        img?.isTemplate = true
        statusItem?.button?.image = img
        statusItem?.button?.toolTip = active ? "깨어있기: 켜짐" : "깨어있기: 꺼짐"
        notchView?.active = active
        notchView?.toolTip = active ? "깨어있기: 켜짐" : "깨어있기: 꺼짐"
        notchView?.setAccessibilityLabel(active ? "깨어있기 켜짐" : "깨어있기 꺼짐")
    }

    func menuWillOpen(_ menu: NSMenu) { rebuildMenu() }

    private func statusText() -> String {
        guard active else { return "꺼짐 — 평소대로 잠듭니다" }
        var s = "켜짐"
        if let end = endDate {
            let left = max(0, Int(end.timeIntervalSinceNow))
            s += String(format: " · 남은 시간 %d:%02d", left / 3600, (left % 3600) / 60)
        } else {
            s += " · 끌 때까지"
        }
        s += lidApplied ? " · 덮개 닫아도 유지" : " · 덮개 닫으면 잠듦"
        return s
    }

    private func item(_ title: String, _ action: Selector?, tag: Int = 0, on: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.tag = tag
        i.state = on ? .on : .off
        return i
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let status = item(statusText(), nil)
        status.isEnabled = false
        menu.addItem(status)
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
        menu.addItem(item("화면도 켜 두기", #selector(toggleDisplay), on: keepDisplay))
        menu.addItem(item("배터리 \(batteryLimit)% 미만이면 자동으로 끄기", #selector(toggleBattery), on: batteryGuard))
        menu.addItem(item("로그인 시 자동 실행", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))

        let posItem = NSMenuItem(title: "위치", action: nil, keyEquivalent: "")
        let posMenu = NSMenu()
        posMenu.addItem(item("오른쪽", #selector(setPlacement(_:)), tag: 0, on: placement == .right))
        posMenu.addItem(item("노치 왼쪽", #selector(setPlacement(_:)), tag: 1, on: placement == .notchLeft))
        posMenu.addItem(.separator())
        let hint = NSMenuItem(title: "⌘ 누른 채 끌어서도 옮길 수 있습니다", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        posMenu.addItem(hint)
        posItem.submenu = posMenu
        menu.addItem(posItem)
        menu.addItem(.separator())

        if Power.hasPermission() {
            menu.addItem(item("관리자 권한 해제…", #selector(removePermission)))
        } else {
            menu.addItem(item("관리자 권한 등록… (덮개 닫힘 유지에 필요)", #selector(addPermission)))
        }
        let quit = NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func startTimed(_ sender: NSMenuItem) { activate(hours: sender.tag == 0 ? nil : sender.tag) }
    @objc private func stop() { deactivate(auto: false) }

    @objc private func toggleLid() {
        lidMode.toggle()
        guard active else { return }
        if lidMode && !lidApplied {
            if Power.hasPermission() || offerPermission(first: false) { lidApplied = Power.setLidSleepDisabled(true) }
            else { lidMode = false }
        } else if !lidMode && lidApplied {
            _ = Power.setLidSleepDisabled(false)
            lidApplied = false
        }
    }

    @objc private func toggleDisplay() {
        keepDisplay.toggle()
        guard active else { return }
        if hasAssertion { IOPMAssertionRelease(assertionID); hasAssertion = false }
        let type = keepDisplay ? "PreventUserIdleDisplaySleep" : "PreventUserIdleSystemSleep"
        hasAssertion = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                   "깨어있기(LidAwake)" as CFString, &assertionID) == kIOReturnSuccess
    }

    @objc private func toggleBattery() { batteryGuard.toggle() }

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
