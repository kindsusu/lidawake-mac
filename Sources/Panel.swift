import AppKit
import SwiftUI

/// The delegate publishes a snapshot. The panel never modifies power settings directly.
struct PanelData {
    var title = "깨어있기 꺼짐"
    var detail = "잠자기 방지 해제됨"
    var symbol = "moon.zzz"
    var warning = false
    var active = false
    var travel = false
    var needsRecovery = false
    var mode = "off"
    var jobs: [String] = []
    var timeLeft = ""
    var endLabel = ""
    var display = false
    var profile = ""
    var profileSummaries: [String: String] = [:]
    var estimate = ""
    var today = ""
    var history: [String] = []
    var autoReason = ""
    var otherAwake = ""
    var protection = ""
    var remainingMinutes = 0
    var hotkeys = false
    var smart = false
}

@MainActor
final class PanelModel: ObservableObject {
    @Published var data = PanelData()
    var send: (String) -> Void = { _ in }
}

// Select the macOS 13 property wrapper when the CLT SDK also exports a newer State macro.
private typealias PanelState<Value> = SwiftUI.State<Value>

private enum PanelPage: String {
    case home = "깨어있기"
    case history = "최근 기록"
    case profiles = "작업 프로필"
    case jobs = "연결한 작업"
    case protection = "배터리·발열 보호"
}

/// A single, constant-size popover keeps the anchor steady as timers and jobs change.
@MainActor
struct AwakePanel: View {
    static let size = NSSize(width: 360, height: 522)

    @ObservedObject var model: PanelModel
    @PanelState private var page: PanelPage = .home
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var data: PanelData { model.data }
    private var dark: Bool { scheme == .dark }
    private var muted: Color { .primary.opacity(contrast == .increased ? 0.90 : 0.73) }
    private var success: Color { dark ? Color(red: 0.49, green: 0.91, blue: 0.78) : Color(red: 0.01, green: 0.39, blue: 0.28) }
    private var caution: Color { dark ? Color(red: 1, green: 0.79, blue: 0.49) : Color(red: 0.54, green: 0.23, blue: 0.01) }
    private var accent: Color { dark ? Color(red: 0.53, green: 0.75, blue: 1) : Color(red: 0.05, green: 0.31, blue: 0.75) }
    private var requiresAttention: Bool { data.warning || data.needsRecovery }
    private var allowSession: Bool { !data.travel && !data.needsRecovery }

    var body: some View {
        VStack(spacing: 0) {
            if page == .home {
                header
            } else {
                HStack(spacing: 7) {
                    Button { page = .home } label: {
                        icon("chevron.left").frame(width: 28, height: 30)
                    }
                    .accessibilityLabel("메인 화면으로 돌아가기")
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                    Text(page.rawValue).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                }
                .padding(.bottom, 12)
            }
            ScrollView(.vertical) {
                Group {
                    switch page {
                    case .home: home
                    case .history: history
                    case .profiles: profiles
                    case .jobs: jobs
                    case .protection: protection
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .id(page)
            Divider().padding(.top, 5)
            footer
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 18)
        .padding(.top, 17)
        .padding(.bottom, 7)
        .frame(width: Self.size.width, height: Self.size.height)
        .background {
            if reduceTransparency {
                Color(nsColor: .windowBackgroundColor)
            } else {
                Rectangle().fill(.regularMaterial)
                    .overlay(dark ? Color(red: 0.10, green: 0.12, blue: 0.19).opacity(0.48)
                                  : Color(red: 0.94, green: 0.95, blue: 0.99).opacity(0.56))
            }
        }
        .onDisappear { page = .home }
    }

    private func icon(_ name: String, size: CGFloat = 15) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .medium))
            .frame(width: 19)
            .accessibilityHidden(true)
    }

    private func binding(_ value: Bool, _ action: String) -> Binding<Bool> {
        Binding(get: { value }, set: { if $0 != value { model.send(action) } })
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 54, height: 54)
                .padding(-5)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(data.title)
                    .font(.system(size: 17, weight: .bold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.88)
                    .accessibilityAddTraits(.isHeader)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: data.symbol).accessibilityHidden(true)
                    Text(data.detail).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(requiresAttention ? caution : (data.active ? success : muted))
                .help(data.detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if allowSession {
                Toggle("깨어있기", isOn: binding(data.active, "power"))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(.blue)
                    .accessibilityLabel("깨어있기")
            }
        }
        .padding(.horizontal, 2)
        .padding(.bottom, 14)
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusCard.padding(.bottom, 13)
            if allowSession {
                timeSelector.padding(.bottom, 13)
                Divider().padding(.bottom, 4)
                switchRow("display", "화면도 켜 두기", data.display, "display")
                row("briefcase", "작업 프로필", value: data.profile) { page = .profiles }
                row("bag", "이동 모드") { model.send("travel") }
            }
            row("checkmark.shield", "배터리·발열 보호", value: data.protection) { page = .protection }
            if !data.estimate.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "battery.75").accessibilityHidden(true)
                    Text(data.estimate).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12))
                .foregroundStyle(muted)
                .padding(.horizontal, 5)
                .padding(.top, 3)
            }
        }
    }

    private var statusCard: some View {
        let warning = requiresAttention
        return VStack(alignment: .leading, spacing: 10) {
            if data.needsRecovery {
                cardHeading("exclamationmark.triangle", "잠자기 설정 복구 필요", warning: true)
                caption("시스템 설정을 확인한 뒤 덮개를 닫아 주세요.")
                pill("복구 다시 시도", "recover", primary: true)
                if data.active { pill("이 앱의 일반 잠자기 방지만 끄기", "power") }
            } else if data.travel {
                cardHeading("bag", "자동 켜기 일시 중지")
                if data.otherAwake.isEmpty {
                    caption("맥이 잠들었는지 확인한 뒤 가방에 넣으세요. 이동 모드를 해제하면 자동 켜기를 다시 사용할 수 있습니다.")
                } else {
                    caption(data.otherAwake)
                    caption("맥이 잠들었는지 확인한 뒤 가방에 넣으세요.")
                }
                pill("이동 모드 해제", "travel")
            } else if data.active && data.mode == "timer" {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    icon("timer", size: 17).foregroundStyle(accent)
                    Text(data.timeLeft.isEmpty ? "\(max(0, data.remainingMinutes))분" : data.timeLeft)
                        .font(.system(size: 26, weight: .bold))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    Text("남음").font(.headline)
                }
                if !data.endLabel.isEmpty { caption(data.endLabel) }
                HStack(spacing: 8) {
                    pill("15분 연장", "extend:15")
                    pill("30분 연장", "extend:30", primary: true)
                }
            } else if data.active && (data.mode == "jobs" || !data.jobs.isEmpty) {
                Button { page = .jobs } label: {
                    HStack {
                        cardHeading("terminal", "마지막 작업이 끝날 때까지")
                        Spacer()
                        chevron
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityHint("연결한 작업 모두 보기")
                ForEach(Array(data.jobs.prefix(2).enumerated()), id: \.offset) { _, name in
                    HStack(spacing: 7) {
                        icon("terminal", size: 13)
                            .foregroundStyle(muted)
                        Text(name).font(.body).lineLimit(1).truncationMode(.middle).help(name)
                        Spacer()
                        Circle().fill(success).frame(width: 6, height: 6).accessibilityHidden(true)
                        Text("실행 중").font(.system(size: 12, weight: .medium)).foregroundStyle(muted)
                    }.accessibilityElement(children: .combine)
                }
                if data.jobs.count > 2 {
                    Button("외 \(data.jobs.count - 2)개 모두 보기") { page = .jobs }
                        .font(.callout).foregroundStyle(accent)
                }
                if data.jobs.isEmpty { caption("연결한 작업의 상태를 확인하고 있습니다.") }
            } else {
                if data.active && data.mode == "auto" {
                    cardHeading("bolt", "자동 켜기")
                } else {
                    cardHeading(data.active ? "sun.max" : "moon.zzz",
                                data.active ? "직접 끌 때까지 유지" : "유지 시간 또는 작업 선택")
                }
                if !data.autoReason.isEmpty { caption(data.autoReason) }
                if !data.active && !data.otherAwake.isEmpty {
                    caption(data.otherAwake)
                } else if data.autoReason.isEmpty {
                    caption(data.active ? "자동 감지로 바꾸려면 설정을 여세요." : "작업을 연결하면 마지막 작업이 끝날 때까지 깨어 있습니다.")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .background {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(warning ? Color.orange.opacity(dark ? 0.17 : 0.13) : Color.white.opacity(dark ? 0.10 : 0.7))
                .overlay {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.42 : 0.08))
                }
        }
    }

    private var timeSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("유지 시간")
                Spacer()
                if data.mode == "jobs" || !data.jobs.isEmpty {
                    Text("타이머로 전환")
                } else {
                    Button("작업 연결…") { model.send("jobs") }
                        .foregroundStyle(accent)
                        .padding(.horizontal, 2)
                        .frame(minHeight: 23)
                        .help("실행 중인 작업을 연결해 모두 끝날 때까지 유지합니다.")
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(muted)
            .padding(.horizontal, 2)
            HStack(spacing: 5) {
                ForEach([30, 60, 120, 0], id: \.self) { minutes in
                    let label = minutes == 0 ? "계속" : (minutes < 60 ? "\(minutes)분" : "\(minutes / 60)시간")
                    pill(label, "time:\(minutes)", primary: data.active && data.mode == "manual" && minutes == 0)
                }
                Button { model.send("more") } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PanelButtonStyle())
                .accessibilityLabel("다른 유지 시간 선택")
                .help("다른 유지 시간 선택")
            }
        }
    }

    private func pill(_ label: String, _ action: String, primary: Bool = false) -> some View {
        Button { model.send(action) } label: {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelButtonStyle(primary: primary))
        .accessibilityLabel(label == "계속" ? "직접 끌 때까지 유지" : label)
    }

    private func cardHeading(_ symbol: String, _ title: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            icon(symbol).foregroundStyle(warning ? caution : accent)
            Text(title).font(.system(size: 14, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(muted)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(muted)
            .accessibilityHidden(true)
    }

    private func switchRow(_ symbol: String, _ label: String, _ on: Bool, _ action: String) -> some View {
        Toggle(isOn: binding(on, action)) {
            HStack(spacing: 10) {
                icon(symbol).foregroundStyle(muted)
                Text(label).fontWeight(.medium)
                Spacer(minLength: 0)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(.horizontal, 4)
        .frame(minHeight: 40)
        .accessibilityLabel(label)
    }

    private func row(_ symbol: String, _ label: String, value: String = "", perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 10) {
                icon(symbol).foregroundStyle(muted)
                Text(label).fontWeight(.medium).layoutPriority(1)
                Spacer(minLength: 0)
                if !value.isEmpty {
                    Text(value).font(.system(size: 12)).foregroundStyle(muted)
                        .multilineTextAlignment(.trailing).lineLimit(2).help(value)
                }
                chevron
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelRowStyle())
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button { page = page == .home ? .history : .home } label: {
                HStack(spacing: 6) {
                    icon(page == .home ? "clock.arrow.circlepath" : "chevron.left", size: 14)
                    Text(page == .home ? "최근 기록" : "메인으로")
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            Spacer()
            Button { model.send("settings") } label: {
                HStack(spacing: 5) {
                    icon("gearshape", size: 14)
                    Text("설정")
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        .buttonStyle(PanelRowStyle())
        .font(.system(size: 13, weight: .medium))
        .padding(.top, 4)
    }

    private var jobs: some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeading("terminal", "마지막 작업이 끝날 때까지 유지")
            ForEach(Array(data.jobs.enumerated()), id: \.offset) { _, name in
                HStack(alignment: .firstTextBaseline) {
                    Text(name).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Text("실행 중").font(.callout).foregroundStyle(success)
                }
                Divider()
            }
            pill("작업 연결…", "jobs", primary: true)
        }
    }

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(["개발", "다운로드", "회의", "외출"], id: \.self) { name in
                Button {
                    model.send("profile:\(name)")
                    page = .home
                } label: {
                    HStack(spacing: 10) {
                        icon(profileIcon(name)).foregroundStyle(muted)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name).fontWeight(.medium)
                            if let summary = data.profileSummaries[name] {
                                caption(summary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        Spacer()
                        if name == data.profile {
                            Image(systemName: "checkmark").foregroundStyle(accent)
                        }
                    }
                    .frame(minHeight: 38)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PanelRowStyle())
                .accessibilityAddTraits(name == data.profile ? .isSelected : [])
            }
            Divider()
            row("slider.horizontal.3", "프로필 편집") { model.send("settings") }
            switchRow("wand.and.stars", "스마트 자동 감지", data.smart, "smart")
            caption("지원하는 AI 앱의 작업 활동을 감지합니다. 작업이 끝날 때까지 확실히 유지하려면 해당 작업을 직접 연결하세요.")
            switchRow("keyboard", "전역 단축키", data.hotkeys, "hotkeys")
            caption("⌃⌥⌘K 켜기·끄기    ⌃⌥⌘E 타이머 30분 연장")
        }
    }

    private func profileIcon(_ name: String) -> String {
        switch name {
        case "개발": return "terminal"
        case "다운로드": return "arrow.down.circle"
        case "회의": return "video"
        default: return "figure.walk"
        }
    }

    private var protection: some View {
        VStack(alignment: .leading, spacing: 13) {
            cardHeading("checkmark.shield", "현재 보호 조건")
            Text(data.protection.isEmpty ? "보호 설정을 확인하세요." : data.protection)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            cardHeading("battery.75", "배터리 사용 예상")
            caption(data.estimate.isEmpty ? "배터리 상태를 확인하는 중입니다." : data.estimate)
            caption("사용량과 발열 상태에 따라 예상 시간이 달라집니다.")
            row("gearshape", "보호 및 알림 설정") { model.send("settings") }
        }
    }

    private var history: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            cardHeading("clock", "오늘의 사용량")
            Text(data.today.isEmpty ? "아직 사용 기록이 없습니다." : data.today)
                .font(.headline).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            if !data.estimate.isEmpty { caption(data.estimate) }
            Divider()
            cardHeading("clock.arrow.circlepath", "최근 활동")
            if data.history.isEmpty {
                caption("켜거나 끈 시각과 이유가 여기에 표시됩니다.")
            } else {
                ForEach(Array(data.history.enumerated()), id: \.offset) { _, item in
                    Text(item).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    Divider()
                }
            }
        }
    }
}

// Native keyboard focus and activation are preserved by styling actual buttons.
private struct PanelButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let surface = Color.white.opacity(scheme == .dark ? 0.12 : 0.82)
        configuration.label
            .foregroundStyle(primary ? Color.white : Color.primary)
            .background(shape.fill(primary ? Color(red: 0.09, green: 0.35, blue: 0.78) : surface))
            .overlay(shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : 0.13)))
            .overlay(shape.fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0)))
    }
}

private struct PanelRowStyle: ButtonStyle {
    @PanelState private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(configuration.isPressed ? 0.15 : hovered ? 0.075 : 0)))
            .onHover { hovered = $0 }
    }
}
