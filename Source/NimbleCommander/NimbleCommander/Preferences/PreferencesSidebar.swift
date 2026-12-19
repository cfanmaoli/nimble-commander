// Copyright (C) 2024-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.

import Cocoa

@MainActor
protocol SidebarSelectableCell: AnyObject {
    func applySelectedAppearance(_ selected: Bool)
}

@MainActor
final class SidebarRowView: NSTableRowView {
    var allowsHoverHighlight: Bool = true {
        didSet {
            if !allowsHoverHighlight && isHovered {
                isHovered = false
            }
        }
    }
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }

    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override var isSelected: Bool {
        didSet {
            updateCellAppearance()
            needsDisplay = true
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovered = false
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        updateCellAppearance()
    }

    private func updateCellAppearance() {
        for subview in subviews {
            if let cell = subview as? SidebarSelectableCell {
                cell.applySelectedAppearance(isSelected)
            }
        }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if allowsHoverHighlight && isHovered && !isSelected {
            let pillRect = bounds.insetBy(dx: 10, dy: 1)
            let path = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
            SettingsPalette.rowHover.setFill()
            path.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let pillRect = bounds.insetBy(dx: 10, dy: 1)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
        SettingsPalette.rowSelection.setFill()
        path.fill()
        SettingsPalette.rowSelectionBorder.setStroke()
        path.lineWidth = 1.0
        path.stroke()

        // Signature Plan B studio left accent bar tucked cleanly inside the pill.
        let barHeight = max(12.0, pillRect.height - 10.0)
        let barRect = NSRect(
            x: pillRect.minX + 1.5,
            y: pillRect.midY - barHeight * 0.5,
            width: 2.5,
            height: barHeight
        )
        let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25)
        SettingsPalette.accentBar.setFill()
        barPath.fill()
    }
}

@MainActor
final class SidebarPaneCellView: NSTableCellView, SidebarSelectableCell {
    let iconView = NSImageView()
    let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .regular)
        titleField.textColor = SettingsPalette.textNav
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconView)
        addSubview(titleField)
        textField = titleField

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 9),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureIcon(for identifier: String, fallbackImage: NSImage?) {
        if let name = symbolName(for: identifier),
           let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            iconView.image = symbol.withSymbolConfiguration(config)
        } else {
            fallbackImage?.isTemplate = true
            iconView.image = fallbackImage
        }
    }

    func applySelectedAppearance(_ selected: Bool) {
        iconView.contentTintColor = selected ? SettingsPalette.iconSelected : SettingsPalette.iconNav
        titleField.textColor = selected ? SettingsPalette.textSelected : SettingsPalette.textNav
        titleField.font = .systemFont(ofSize: 13, weight: selected ? .medium : .regular)
    }
}

@MainActor
final class SidebarSearchCellView: NSTableCellView, SidebarSelectableCell {
    let iconView = NSImageView()
    let titleField = NSTextField(labelWithString: "")
    let subtitleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = SettingsPalette.textPrimary
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.font = .systemFont(ofSize: 11)
        subtitleField.textColor = SettingsPalette.textSecondary
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconView)
        addSubview(titleField)
        addSubview(subtitleField)
        textField = titleField

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 9),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 5),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureIcon(for identifier: String, fallbackImage: NSImage?) {
        if let name = symbolName(for: identifier),
           let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            iconView.image = symbol.withSymbolConfiguration(config)
        } else {
            fallbackImage?.isTemplate = true
            iconView.image = fallbackImage
        }
    }

    func applySelectedAppearance(_ selected: Bool) {
        iconView.contentTintColor = selected ? SettingsPalette.iconSelected : SettingsPalette.iconNav
        titleField.textColor = selected ? SettingsPalette.textSelected : SettingsPalette.textNav
        subtitleField.textColor = selected ? SettingsPalette.textNav : SettingsPalette.textSecondary
    }
}

@MainActor
final class SidebarSectionCellView: NSTableCellView {
    let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 11, weight: .semibold)
        titleField.textColor = SettingsPalette.textMuted
        titleField.lineBreakMode = .byTruncatingTail
        addSubview(titleField)
        textField = titleField

        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            titleField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
final class SettingsDetailDocumentView: NSView {
    var onAppearanceChanged: (() -> Void)?

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }
}

@MainActor
final class SidebarTableView: NSTableView {
    private var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?
    private var windowResignToken: NotificationToken?
    private var scrollToken: NotificationToken?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        updateHoveredRowFromCurrentMouse()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowResignToken = nil
        scrollToken = nil
        clearHoveredRow()

        if let window {
            let token = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.clearHoveredRow()
                }
            }
            windowResignToken = NotificationToken(token)
        }

        if let clipView = enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            let token = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateHoveredRowFromCurrentMouse()
                }
            }
            scrollToken = NotificationToken(token)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateHoveredRow(from: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateHoveredRow(from: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearHoveredRow()
    }

    override func reloadData() {
        clearHoveredRow()
        super.reloadData()
        updateHoveredRowFromCurrentMouse()
    }

    private func updateHoveredRow(from event: NSEvent) {
        guard let window, window.isKeyWindow else {
            clearHoveredRow()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point) else {
            clearHoveredRow()
            return
        }
        setHoveredRow(row(at: point))
    }

    private func updateHoveredRowFromCurrentMouse() {
        guard let window, window.isKeyWindow else {
            clearHoveredRow()
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard visibleRect.contains(point) else {
            clearHoveredRow()
            return
        }
        setHoveredRow(row(at: point))
    }

    private func clearHoveredRow() {
        setHoveredRow(-1)
    }

    private func setHoveredRow(_ candidate: Int) {
        var effectiveRow = -1
        if candidate >= 0 && candidate < numberOfRows,
           let rowView = rowView(atRow: candidate, makeIfNecessary: false) as? SidebarRowView,
           rowView.allowsHoverHighlight {
            effectiveRow = candidate
        }
        guard effectiveRow != hoveredRow else { return }

        if hoveredRow >= 0 && hoveredRow < numberOfRows,
           let previous = rowView(atRow: hoveredRow, makeIfNecessary: false) as? SidebarRowView {
            previous.isHovered = false
        }
        hoveredRow = effectiveRow
        if hoveredRow >= 0 && hoveredRow < numberOfRows,
           let current = rowView(atRow: hoveredRow, makeIfNecessary: false) as? SidebarRowView {
            current.isHovered = true
        }
    }
}

@MainActor
final class SettingsSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let searchContainer = SettingsSearchFieldContainer()
    private let scrollView = NSScrollView()
    private let tableView = SidebarTableView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var rows: [SidebarRowItem] = []
    private var normalRows: [SidebarRowItem] = []
    private var panesByIdentifier: [String: SettingsPaneController] = [:]
    private var isUpdatingSelection = false
    private var selectionChangedDuringClick = false

    var onSelectPane: ((String) -> Void)?
    var onSearchTextChanged: ((String) -> Void)?
    var onSelectSearchMatch: ((NCSettingsSearchMatch) -> Void)?

    override func loadView() {
        let root = SettingsSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 212, height: 640),
            fillColor: SettingsPalette.sidebarBackground,
            isOpaqueSurface: true
        )

        searchContainer.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.textField.delegate = self
        searchContainer.clearButton.target = self
        searchContainer.clearButton.action = #selector(onClearSearchClicked(_:))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SidebarColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 1)
        tableView.allowsEmptySelection = false
        tableView.allowsMultipleSelection = false
        tableView.floatsGroupRows = false
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.action = #selector(onSidebarTableClicked(_:))

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = SettingsPalette.sidebarBackground
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.stringValue = localizedPrefs("No Matching Settings", comment: "Settings search empty state")
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = SettingsPalette.textSecondary
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        root.addSubview(searchContainer)
        root.addSubview(scrollView)
        root.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            searchContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: 38),
            searchContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            searchContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: searchContainer.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 32),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
        ])

        view = root
    }

    func configure(groups: [(String?, [SettingsPaneController])]) {
        var built: [SidebarRowItem] = []
        var lookup: [String: SettingsPaneController] = [:]
        for (header, panes) in groups where !panes.isEmpty {
            if let header, !header.isEmpty {
                built.append(.sectionHeader(header))
            }
            for pane in panes {
                built.append(.pane(pane))
                lookup[paneIdentifier(pane)] = pane
            }
        }
        normalRows = built
        panesByIdentifier = lookup
        rows = built
        emptyLabel.isHidden = true
        tableView.reloadData()
    }

    func showSearchResults(_ matches: [NCSettingsSearchMatch], activeQuery: Bool) {
        selectionChangedDuringClick = false
        if !activeQuery {
            rows = normalRows
            emptyLabel.isHidden = true
            tableView.reloadData()
            return
        }
        rows = matches.map { .searchMatch($0) }
        emptyLabel.isHidden = !matches.isEmpty
        tableView.reloadData()
        if !matches.isEmpty {
            isUpdatingSelection = true
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            isUpdatingSelection = false
        }
    }

    func highlightPane(identifier: String) {
        guard searchContainer.textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        for (index, item) in rows.enumerated() {
            if case let .pane(pane) = item, paneIdentifier(pane) == identifier {
                isUpdatingSelection = true
                tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                tableView.scrollRowToVisible(index)
                isUpdatingSelection = false
                return
            }
        }
    }

    func focusSearchField() {
        view.window?.makeFirstResponder(searchContainer.textField)
        searchContainer.textField.currentEditor()?.selectAll(nil)
    }

    @objc private func onSidebarTableClicked(_ sender: Any?) {
        if selectionChangedDuringClick {
            selectionChangedDuringClick = false
            return
        }
        let row = tableView.clickedRow
        guard row >= 0 && row < rows.count else { return }
        if case let .searchMatch(match) = rows[row] {
            onSelectSearchMatch?(match)
        }
    }

    @objc private func onClearSearchClicked(_ sender: Any?) {
        searchContainer.textField.stringValue = ""
        searchContainer.updateRightAccessoryVisibility()
        onSearchTextChanged?("")
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        searchContainer.isFocused = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        searchContainer.isFocused = false
    }

    func controlTextDidChange(_ obj: Notification) {
        let text = searchContainer.textField.stringValue
        searchContainer.updateRightAccessoryVisibility()
        onSearchTextChanged?(text)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !searchContainer.textField.stringValue.isEmpty {
                onClearSearchClicked(nil)
                return true
            }
            return false
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            moveSearchSelection(delta: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            moveSearchSelection(delta: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            activateSelectedSearchMatch()
            return true
        }
        return false
    }

    private func moveSearchSelection(delta: Int) {
        guard !rows.isEmpty else { return }
        let current = tableView.selectedRow
        let start = current < 0 ? (delta > 0 ? -1 : rows.count) : current
        var next = start + delta
        while next >= 0 && next < rows.count {
            if case .sectionHeader = rows[next] {
                next += delta
                continue
            }
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return
        }
    }

    private func activateSelectedSearchMatch() {
        let row = tableView.selectedRow
        guard row >= 0 && row < rows.count else { return }
        if case let .searchMatch(match) = rows[row] {
            onSelectSearchMatch?(match)
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = SidebarRowView()
        if case .sectionHeader = rows[row] {
            rowView.allowsHoverHighlight = false
        }
        return rowView
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .sectionHeader = rows[row] {
            return false
        }
        return true
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .sectionHeader:
            return 26
        case .pane:
            return 28
        case .searchMatch:
            return 42
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let selected = tableView.selectedRow == row
        switch rows[row] {
        case let .sectionHeader(title):
            let id = NSUserInterfaceItemIdentifier("SidebarSectionCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? SidebarSectionCellView)
                ?? SidebarSectionCellView()
            cell.identifier = id
            cell.titleField.stringValue = title
            return cell

        case let .pane(pane):
            let id = NSUserInterfaceItemIdentifier("SidebarPaneCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? SidebarPaneCellView)
                ?? SidebarPaneCellView()
            cell.identifier = id
            cell.titleField.stringValue = pane.toolbarItemLabel
            cell.configureIcon(for: paneIdentifier(pane), fallbackImage: pane.toolbarItemImage)
            cell.applySelectedAppearance(selected)
            return cell

        case let .searchMatch(match):
            let id = NSUserInterfaceItemIdentifier("SidebarSearchCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? SidebarSearchCellView)
                ?? SidebarSearchCellView()
            cell.identifier = id
            cell.titleField.stringValue = match.title
            if !match.sectionTitle.isEmpty {
                cell.subtitleField.stringValue = "\(match.paneTitle) · \(match.sectionTitle)"
            } else {
                cell.subtitleField.stringValue = match.paneTitle
            }
            let fallback = panesByIdentifier[match.paneIdentifier]?.toolbarItemImage
            cell.configureIcon(for: match.paneIdentifier, fallbackImage: fallback)
            cell.applySelectedAppearance(selected)
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelection else { return }
        selectionChangedDuringClick = true
        DispatchQueue.main.async { [weak self] in
            self?.selectionChangedDuringClick = false
        }
        let row = tableView.selectedRow
        guard row >= 0 && row < rows.count else { return }
        switch rows[row] {
        case .sectionHeader:
            break
        case let .pane(pane):
            onSelectPane?(paneIdentifier(pane))
        case let .searchMatch(match):
            onSelectSearchMatch?(match)
        }
    }
}

