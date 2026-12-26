import AppKit

@MainActor
final class JobPicker: NSObject, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let choices: [JobIdentity]
    private var filtered: [JobIdentity]
    private var selected: Set<JobIdentity>
    private let query = NSSearchField()
    private let table = NSTableView()
    private let count = NSTextField(labelWithString: "")

    init(choices: [JobIdentity], selection: [JobIdentity]) {
        self.choices = choices
        filtered = choices
        selected = Set(selection)
    }

    func choose() -> [JobIdentity]? {
        let a = NSAlert()
        a.messageText = "작업이 끝날 때까지 유지"
        a.informativeText = "선택한 마지막 프로세스가 끝나면 이 앱의 잠자기 방지를 해제합니다. 기존 타이머를 대신합니다. 여러 단계를 실행하면 전체를 기다리는 상위 프로세스를 선택하세요."
        a.addButton(withTitle: "연결")
        a.addButton(withTitle: "취소")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 332))
        query.frame = NSRect(x: 0, y: 304, width: 390, height: 26)
        query.placeholderString = "이름 또는 프로세스 번호 검색"
        query.delegate = self
        box.addSubview(query)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 29, width: 390, height: 266))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let col = NSTableColumn(identifier: .init("job"))
        col.width = 365
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 25
        table.usesAlternatingRowBackgroundColors = true
        table.delegate = self
        table.dataSource = self
        table.allowsEmptySelection = true
        scroll.documentView = table
        box.addSubview(scroll)
        count.frame = NSRect(x: 1, y: 2, width: 385, height: 20)
        box.addSubview(count)
        a.accessoryView = box
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        a.window.initialFirstResponder = query
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        return choices.filter { selected.contains($0) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let job = filtered[row]
        let check = NSButton(checkboxWithTitle: "\(job.name)   ·   PID \(job.pid)", target: self, action: #selector(tick(_:)))
        check.tag = row
        check.state = selected.contains(job) ? .on : .off
        return check
    }
    @objc private func tick(_ sender: NSButton) {
        guard filtered.indices.contains(sender.tag) else { return }
        let job = filtered[sender.tag]
        if sender.state == .on { selected.insert(job) } else { selected.remove(job) }
        updateCount()
    }
    func controlTextDidChange(_ obj: Notification) { refresh() }
    private func updateCount() { count.stringValue = "\(selected.count)개 선택 · 작업의 실행 인수는 표시하거나 저장하지 않습니다." }
    private func refresh() {
        let text = query.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        filtered = choices.filter { text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) || String($0.pid).contains(text) }
        table.reloadData()
        updateCount()
    }
}
