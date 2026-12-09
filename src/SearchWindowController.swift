import AppKit

/// 手动搜索歌词窗口：自动匹配不对时，让用户自己选一个版本。
final class SearchWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private var results: [LyricCandidate] = []
    private var searchTask: Task<Void, Never>?
    private var videoDuration: Double = 0
    var onPick: ((LyricCandidate) -> Void)?
    var onResults: ((Int) -> Void)?
    var resultCount: Int { results.count }

    private let field = NSTextField()
    private let status = NSTextField(labelWithString: "")
    private let useButton = NSButton(title: "使用这个字幕", target: nil, action: #selector(useSelected))
    private let table = NSTableView()

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 480),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "搜索字幕"
        window.tabbingMode = .disallowed
        self.init(window: window)
        build()
        window.center()
    }

    private func build() {
        guard let content = window?.contentView else { return }
        let searchButton = NSButton(title: "搜索", target: self, action: #selector(runSearch))
        searchButton.bezelStyle = .rounded
        searchButton.keyEquivalent = "\r"

        field.placeholderString = "输入歌名、歌手关键词"
        field.font = NSFont.systemFont(ofSize: 14)
        field.cell?.usesSingleLineMode = true
        useButton.target = self
        useButton.isEnabled = false
        let cancelButton = NSButton(title: "关闭", target: self, action: #selector(closeWindow))
        cancelButton.bezelStyle = .rounded
        status.textColor = .secondaryLabelColor
        status.font = NSFont.systemFont(ofSize: 12)
        status.lineBreakMode = .byTruncatingTail

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        table.doubleAction = #selector(useSelected)
        table.target = self
        let columns: [(String, String, CGFloat)] = [("title", "歌名", 260), ("artist", "歌手", 190),
                                                    ("duration", "时长", 70), ("source", "来源", 80)]
        for (id, title, width) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.resizingMask = .autoresizingMask
            table.addTableColumn(col)
        }

        for v in [searchButton, field, useButton, cancelButton, status, scroll] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            field.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            field.trailingAnchor.constraint(equalTo: searchButton.leadingAnchor, constant: -8),
            searchButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            searchButton.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            searchButton.widthAnchor.constraint(equalToConstant: 76),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -10),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            useButton.trailingAnchor.constraint(equalTo: cancelButton.leadingAnchor, constant: -8),
            cancelButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            useButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            cancelButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            useButton.leadingAnchor.constraint(greaterThanOrEqualTo: status.trailingAnchor, constant: 12),
        ])
    }

    func open(keyword: String, videoDuration: Double) {
        self.videoDuration = videoDuration
        field.stringValue = keyword
        showWindow(nil)
        AppDelegate.activateApp()
        window?.makeFirstResponder(field)
        if results.isEmpty { runSearch() }
    }

    @objc private func runSearch() {
        let keyword = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return }
        window?.makeFirstResponder(nil)
        status.stringValue = "正在搜索…"
        useButton.isEnabled = false
        results = []
        table.reloadData()
        searchTask?.cancel()
        let duration = videoDuration
        searchTask = Task { [weak self] in
            let list = await LyricsResolver.searchAll(SearchQuery(keyword: keyword, title: nil, artist: nil), limit: 12)
            var seen = Set<String>()
            var unique: [LyricCandidate] = []
            for c in list where seen.insert("\(c.provider)|\(c.id)").inserted { unique.append(c) }
            if duration > 0 {
                unique.sort { abs($0.duration - duration) < abs($1.duration - duration) }
            }
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.results = unique
                self.table.reloadData()
                if !unique.isEmpty {
                    self.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    self.useButton.isEnabled = true
                }
                self.status.stringValue = unique.isEmpty
                    ? "没有找到结果，换个关键词试试"
                    : "共 \(unique.count) 个结果，来自 网易云 / QQ音乐 / LRCLIB；双击即可使用"
                self.onResults?(unique.count)
            }
        }
    }

    @objc private func useSelected() {
        let row = table.selectedRow
        guard row >= 0, row < results.count else { return }
        let pick = results[row]
        closeWindow()
        onPick?(pick)
    }

    /// 供自动化测试：选择第 row 个结果并应用。
    func pickRow(_ row: Int) {
        guard row >= 0, row < results.count else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        useSelected()
    }

    @objc private func closeWindow() {
        window?.orderOut(nil)
    }

    // MARK: - 表格

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < results.count, let column = tableColumn else { return nil }
        let c = results[row]
        let text: String
        switch column.identifier.rawValue {
        case "title": text = c.title
        case "artist": text = c.artist
        case "duration": text = String(format: "%d:%02d", Int(c.duration) / 60, Int(c.duration) % 60)
        default: text = c.provider
        }
        if let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView {
            cell.textField?.stringValue = text
            return cell
        }
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.identifier = column.identifier
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}
