// Render a fake session in a window that is never ordered on screen. No system power calls.
import AppKit
import SwiftUI
@main enum Preview {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.applicationIconImage = NSImage(contentsOfFile: "AppIcon.icns")
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        for scene in ["jobs","timer","travel","recovery","auto","off"] {
            let model = PanelModel()
            var d = PanelData()
            d.title = "덮개 닫아도 유지"
            d.detail = "시스템 설정 확인됨"
            d.symbol = "sunrise.fill"
            d.mode = scene
            d.active = true
            d.profile = "개발"
            d.estimate = "충전기 연결 중"
            d.protection = "20% 미만 · 심한 발열"
            if scene == "jobs" { d.jobs = ["xcodebuild · 3211","node · 4079"] }
            if scene == "timer" { d.remainingMinutes = 10; d.timeLeft = "10분"; d.endLabel = "16:30 종료 예정 · 곧 종료됩니다" }
            if scene == "auto" { d.autoReason = "Codex (ChatGPT), Claude 실행 중" }
            if scene == "travel" {
                d.active = false; d.travel = true; d.title = "이동 모드"; d.detail = "이 앱의 잠자기 방지 해제됨"
                d.symbol = "bag.fill"; d.otherAwake = "다른 프로세스 2개가 잠자기 또는 화면 꺼짐을 막고 있습니다."
            }
            if scene == "recovery" { d.needsRecovery = true;d.warning = true;d.title = "설정 복구 필요"; d.detail = "덮개 설정 해제를 확인하지 못함";d.symbol = "exclamationmark.triangle.fill"; d.active = false }
            if scene == "off" { d.title = "깨어있기 꺼짐"; d.symbol = "moon.zzz"; d.detail = "잠자기 방지 해제됨"; d.active = false }
            model.data = d
            let view = NSHostingView(rootView: AwakePanel(model:model))
            let rect = NSRect(origin: .zero, size: AwakePanel.size)
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scene == "timer" || scene == "travel" ? .darkAqua : .aqua)
            window.contentView = view
            view.frame = rect
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            guard let bmp = view.bitmapImageRepForCachingDisplay(in: rect) else { fatalError() }
            view.cacheDisplay(in: rect, to: bmp)
            try bmp.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(scene+".png"))
        }
        print("Rendered 6 native previews")
    }
}
